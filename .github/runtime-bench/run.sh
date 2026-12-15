#!/bin/bash
# runtime-bench.yml の各ジョブが使う計測スクリプト（フォーク専用）。
#
#   run.sh build <tree> <out>            make all と make bench、optcarrot を作って <out> に成果物を置く
#   run.sh callgrind <base> <head> <k> <n> <out>
#                                        ベンチマークの k/n 番目の組を callgrind で数える（base と head の成果物を比べる）
#   run.sh buildtime <base-tree> <head-tree> <out>
#                                        同じランナーで、sp_poly_cold.o（全バリアント）と make all の CPU 時間を比べる
#   run.sh summary <dir>                 各ジョブの結果を Markdown の表にまとめる
set -euo pipefail

cmd=$1; shift

case "$cmd" in
  build)
    tree=$1 out=$2
    mkdir -p "$out"; out=$(cd "$out" && pwd)
    mkdir -p "$out/bench" "$out/optcarrot"
    ( cd "$tree" && make -j"$(nproc)" all >/dev/null )
    ( cd "$tree" && make bench ) > "$out/bench.log" 2>&1 || true
    grep -E '^Benchmarks:' "$out/bench.log" > "$out/bench-results.txt" || true
    cat "$out/bench-results.txt"
    # make bench は終わると build/bench-results を消すので、計測用のバイナリは spinel で作り直す
    # （spinel が既定の最適化と、プログラムに合うランタイムを選んでリンクする）
    for f in "$tree"/benchmark/*.rb; do
      b=$(basename "$f" .rb)
      ( cd "$tree" && timeout 300 bin/spinel "benchmark/$b.rb" -o "$out/bench/$b.bin" >/dev/null 2>&1 ) || echo "build failed: $b"
    done
    ls "$out/bench" | wc -l
    ( cd "$tree" && make optcarrot OPTCARROT_RUNS=3 ) > "$out/optcarrot.log" 2>&1 || true
    cp "$tree/build/optcarrot-single" "$out/optcarrot/" 2>/dev/null || true
    grep -E 'checksum|fps' "$out/optcarrot.log" | tail -4 || true
    ;;

  callgrind)
    base=$1 head=$2 k=$3 n=$4 out=$5
    mkdir -p "$out"; out=$(cd "$out" && pwd)
    : > "$out/callgrind.tsv"
    # 計測対象: ベンチマーク（base / head の両方にバイナリがあるもの）と optcarrot（k=1 の組が受け持つ）
    list=$(ls "$head/bench" | sed 's/\.bin$//' | sort | awk -v k="$k" -v n="$n" 'NR % n == k % n')
    [ "$k" = 1 ] && list="$list optcarrot"
    for b in $list; do
      if [ "$b" = optcarrot ]; then fb=$base/optcarrot/optcarrot-single; fh=$head/optcarrot/optcarrot-single
      else fb=$base/bench/$b.bin; fh=$head/bench/$b.bin; fi
      if [ ! -f "$fb" ] || [ ! -f "$fh" ]; then printf '%s\tmissing\t\t\n' "$b" >> "$out/callgrind.tsv"; continue; fi
      if cmp -s "$fb" "$fh"; then printf '%s\tidentical\t\t\n' "$b" >> "$out/callgrind.tsv"; continue; fi
      irs=()
      for f in "$fb" "$fh"; do
        cg=$(mktemp)
        if timeout 1800 valgrind --tool=callgrind --callgrind-out-file="$cg" "$f" >/dev/null 2>"$cg.err"; then
          irs+=("$(sed -n 's/^summary: \([0-9]*\).*/\1/p' "$cg" | head -1)")
        else
          irs+=("fail")
        fi
        rm -f "$cg" "$cg.err"
      done
      printf '%s\tmeasured\t%s\t%s\n' "$b" "${irs[0]}" "${irs[1]}" | tee -a "$out/callgrind.tsv"
    done
    ;;

  buildtime)
    base=$1 head=$2 out=$3
    mkdir -p "$out"; out=$(cd "$out" && pwd)
    : > "$out/buildtime.tsv"
    # 1) sp_poly_cold.o を全バリアントぶん作り直す CPU 時間（交互に 3 回）
    objs() { ( cd "$1" && find build -name sp_poly_cold.o | sort ); }
    for i in 1 2 3; do
      for side in base head; do
        t=$base; [ $side = head ] && t=$head
        o=$(objs "$t" | tr '\n' ' ')
        ( cd "$t" && rm -f $o && /usr/bin/time -f '%U %S' -o "$out/t.txt" env NO_CCACHE=1 make -j1 $o >/dev/null )
        printf 'poly_cold\t%s\t%s\t%s\n' $side $i "$(awk '{print $1+$2}' "$out/t.txt")" | tee -a "$out/buildtime.tsv"
      done
    done
    # 2) make all をまっさらから（1 回ずつ）
    for side in base head; do
      t=$base; [ $side = head ] && t=$head
      ( cd "$t" && git clean -fdxq -e vendor/ && s=$(date +%s.%N) && \
        /usr/bin/time -f '%U %S' -o "$out/t.txt" env NO_CCACHE=1 make -j"$(nproc)" all >/dev/null && \
        e=$(date +%s.%N) && echo "$e - $s" | bc > "$out/wall.txt" )
      printf 'make_all_cpu\t%s\t1\t%s\n' $side "$(awk '{print $1+$2}' "$out/t.txt")" | tee -a "$out/buildtime.tsv"
      printf 'make_all_wall\t%s\t1\t%s\n' $side "$(cat "$out/wall.txt")" | tee -a "$out/buildtime.tsv"
    done
    ;;

  summary)
    dir=$1
    echo "### Build time (same runner)"
    echo
    echo "| what | base | head | head/base |"
    echo "|---|---|---|---|"
    cat "$dir"/*/buildtime.tsv 2>/dev/null | awk -F'\t' '{s[$1,$2]+=$4; n[$1,$2]++; k[$1]=1}
      END{for (w in k) { b=s[w,"base"]/n[w,"base"]; h=s[w,"head"]/n[w,"head"]; printf "| %s | %.1f s | %.1f s | %.3f |\n", w, b, h, h/b }}' | sort
    echo
    echo "### callgrind (instructions, total of the program's run)"
    echo
    cat "$dir"/*/callgrind.tsv > "$dir/all-callgrind.tsv" 2>/dev/null || true
    awk -F'\t' '{c[$2]++} END{for (k in c) printf "- %s: %d\n", k, c[k]}' "$dir/all-callgrind.tsv" | sort
    echo
    echo "| program | base Ir | head Ir | head/base |"
    echo "|---|---|---|---|"
    awk -F'\t' '$2=="measured" && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {printf "%s\t%s\t%s\t%.4f\n", $1, $3, $4, $4/$3}' "$dir/all-callgrind.tsv" |
      sort -t$'\t' -k4,4 -gr | awk -F'\t' '{printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4}'
    awk -F'\t' '$2=="measured" && ($3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/) {printf "| %s | %s | %s | (failed) |\n", $1, $3, $4}' "$dir/all-callgrind.tsv"
    echo
    awk -F'\t' '$2=="measured" && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {b+=$3; h+=$4; n++; r=$4/$3; if (r>mx) mx=r; if (mn==0||r<mn) mn=r}
      END{ if (n) printf "measured %d programs: total head/base %.4f, worst %.4f, best %.4f\n", n, h/b, mx, mn }' "$dir/all-callgrind.tsv"
    echo
    echo "### make bench / optcarrot"
    echo
    for side in base head; do
      sed "s/^/- $side: /" "$dir"/build-$side/bench-results.txt 2>/dev/null || true
      grep -hE 'checksum' "$dir"/build-$side/optcarrot.log 2>/dev/null | tail -1 | sed "s/^/- $side optcarrot: /" || true
    done
    ;;
  *) echo "unknown: $cmd" >&2; exit 2 ;;
esac
