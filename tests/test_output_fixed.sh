#!/bin/bash
# 本番の入出力先と所有者を、一時ディレクトリと実行ユーザーに置換したコピーだけを実行する。
set -euo pipefail
export LC_ALL=C TZ=JST-9
unset ZIP ZIPOPT UNZIP UNZIPOPT
cd "$(dirname "$0")/.."
root=$(mktemp -d /tmp/output-fixed.XXXXXXXX)
trap 'rm -rf -- "$root"' EXIT
trap 'printf "テスト失敗（行 %d）\n" "$LINENO" >&2' ERR
home="$root/home"
work="$home/work"
logs="$root/logs"
uid=$(id -u)
for script in output_{logs,perf}_fixed.sh; do
    bash -n "$script"
    sed -e "s|/mnt/logs|$logs|g" -e "s|/home/spfai001|$home|g" \
        -e "s|^readonly owner=spfai001$|owner=\$(id -un)|" "$script" > "$root/$script"
    if grep -Eq '/mnt/logs|/home/spfai001|spfai001' "$root/$script"; then
        echo "テスト用パスへの置換に失敗しました" >&2
        exit 1
    fi
done

run_case() {
    local status=0
    bash "$root/output_$1_fixed.sh" > "$root/stdout" 2> "$root/stderr" || status=$?
    if (( status != $2 )); then
        cat "$root/stdout" "$root/stderr" >&2
        printf '%s の終了コードは %d、期待値は %d\n' "$1" "$status" "$2" >&2
        exit 1
    fi
    if (( status != 0 )); then grep -Fq '[失敗]' "$root/stderr"; fi
    [[ -z $(command -p find "$home" -name '.logs.*' -o -name '.perf.*') ]]
}

mkdir -p "$logs"
daily="$work/logs_today.zip"
run_case logs 12
[[ ! -e $daily ]]
today=$(date +%F)
start=$(date -d "$today" +%s)
end=$(date -d "$today +1 day" +%s)
printf 'one' > "$logs/start"
touch -d "@$((start - 1)).999999999" "$logs/old"
touch -d "@$start" "$logs/start"
touch -d "@$((end - 1)).999999999" "$logs/last"
touch -d "@$end" "$logs/tomorrow"
touch "$logs/a * [1]" "$logs/"$'line\nbreak' "$logs/"$'return\r'
run_case logs 0
printf '%s\n' 'ログ収集処理を開始します' 'ログ収集処理を終了します' > "$root/expected"
cmp "$root/expected" "$root/stdout"
grep -Fq '5 件' "$root/stderr"
[[ $(stat -c '%a %u' "$daily") == "600 $uid" ]]
unzip -tqq "$daily"
unzip -qq "$daily" -d "$root/unpacked"
[[ -f $root/unpacked/start && -f $root/unpacked/last && -f "$root/unpacked/a * [1]" ]]
[[ ! -e $root/unpacked/old && ! -e $root/unpacked/tomorrow ]]
[[ $(unzip -Z1 "$daily" | wc -l) == 5 ]]
printf 'two' > "$logs/start"
touch -d "@$start" "$logs/start"
run_case logs 0
[[ $(unzip -p "$daily" start) == two ]]
# 前回作成より古い入力だけなら再圧縮が不要。削除された項目は再利用時にも除外する。
mv "$logs/"$'line\nbreak' "$logs/"$'return\r' "$root/"
sleep 1
run_case logs 0
inode=$(stat -c %i "$daily")
run_case logs 0
grep -Fq '変更がない' "$root/stderr"
[[ $(stat -c %i "$daily") == "$inode" ]]
mv "$logs/last" "$root/"
run_case logs 0
[[ $(unzip -Z1 "$daily" | wc -l) == 2 ]]
cp "$daily" "$root/before.zip"
mkdir "$root/bin"
printf '#!/bin/bash\nexit 18\n' > "$root/bin/zip"
chmod +x "$root/bin/zip"
PATH="$root/bin:$PATH" run_case logs 18
cmp "$daily" "$root/before.zip"
mkdir "$root/partial"
printf '#!/bin/bash\nprintf "./start\\n"\nexit 23\n' > "$root/partial/find"
chmod +x "$root/partial/find"
PATH="$root/partial:$PATH" run_case logs 23
cmp "$daily" "$root/before.zip"
mv "$logs" "$root/previous"
mkdir "$logs"
run_case logs 12
cmp "$daily" "$root/before.zip"
(
    flock -n 7
    run_case logs 1
    grep -Fq 'ロック' "$root/stderr"
) 7< "$work"
echo 'OK  当日境界・特殊文字・同一時刻の更新・再利用・検索失敗・圧縮失敗・0件・排他'

front="$home/front_perf_all.zip"
back="$home/back_perf_all.zip"
mkdir -p "$logs/front/logs/a b/perf/sub" "$logs/back/logs/xy/perf" "$work/front"
printf 'data' > "$logs/front/logs/a b/perf/sub/.hidden"
printf 'old' > "$work/front/stale.zip"
run_case perf 0
for archive in "$front" "$back"; do
    unzip -tqq "$archive"
    [[ $(stat -c '%a %u' "$archive") == "600 $uid" ]]
done
inner='front_logs_a b_perf.zip'
[[ $(unzip -Z1 "$front") == "$inner" ]]
[[ $(unzip -Z1 "$back") == back_logs_xy_perf.zip ]]
unzip -p "$front" "$inner" > "$root/inner.zip"
cmp "$root/inner.zip" "$work/front/$inner"
[[ $(unzip -p "$root/inner.zip" 'front/logs/a b/perf/sub/.hidden') == data ]]
[[ $(cat "$work/front/stale.zip") == old ]]
grep -Fq '[バック 完了]' "$root/stderr"
cp "$front" "$root/front.zip"
PATH="$root/bin:$PATH" run_case perf 18
cmp "$front" "$root/front.zip"
cmp "$root/inner.zip" "$work/front/$inner"
ln -s "$root/front.zip" "$logs/front/logs/a b/perf/link"
run_case perf 1
grep -Fq 'シンボリックリンク' "$root/stderr"
cmp "$front" "$root/front.zip"
mv "$logs/front/logs/a b" "$root/previous-perf"
run_case perf 12
cmp "$front" "$root/front.zip"
mkdir -p "$logs/front/logs/a_b/perf" "$logs/front/logs/a/b/perf"
run_case perf 1
grep -Fq '重複' "$root/stderr"
cmp "$front" "$root/front.zip"
mv "$logs/front/logs/a_b" "$root/collision"
mkdir -p "$logs/front/logs/"$'日本語[*]\n'/perf
run_case perf 0
[[ $(unzip -Z1 "$front" | wc -l) == 2 ]]
[[ -f "$work/front/"$'front_logs_日本語[*]\n_perf.zip' ]]
[[ -f "$work/front/$inner" ]]
unzip -tqq "$front"
echo 'OK  個別・集約ZIP、空ディレクトリ、過去分の除外、リンク、名前の衝突'
