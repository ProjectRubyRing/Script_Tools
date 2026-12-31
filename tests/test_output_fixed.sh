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

# run_case 種別 期待する終了コード [スクリプトの引数...]
run_case() {
    local status=0
    bash "$root/output_$1_fixed.sh" "${@:3}" > "$root/stdout" 2> "$root/stderr" || status=$?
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
# 圧縮中（読み取り後、ZIP完成前）に同時刻・同サイズで差し替えられた入力も次回に反映する。
real_zip=$(command -v zip)
mkdir "$root/slow"
printf 'abc' > "$logs/race"
touch -d "@$((start + 100))" "$logs/race"
cat > "$root/slow/zip" <<SLOW
#!/bin/bash
"$real_zip" "\$@" || exit
for arg; do [[ \$arg == *.zip ]] && out=\$arg; done
sleep 1.2
printf 'XYZ' > "$logs/race"
touch -d "@$((start + 100))" "$logs/race"
sleep 1.2
touch -- "\$out"
SLOW
chmod +x "$root/slow/zip"
PATH="$root/slow:$PATH" run_case logs 0
[[ $(unzip -p "$daily" race) == abc ]]
run_case logs 0
[[ $(unzip -p "$daily" race) == XYZ ]]
# 検索後にローテーションなどで消えた入力は除外し、残りを保存する。作り直す経路で確認する。
printf 'new' > "$logs/start"
touch -d "@$start" "$logs/start"
mkdir "$root/vanish"
vanish_before_zip() {
    printf '#!/bin/bash\nrm -f -- %q\nexec %q "$@"\n' "$logs/$1" "$real_zip" > "$root/vanish/zip"
}
vanish_before_zip race
chmod +x "$root/vanish/zip"
PATH="$root/vanish:$PATH" run_case logs 0
[[ ! -e $logs/race ]]
[[ $(unzip -Z1 "$daily" | sort | tr '\n' '/') == 'a * [1]/start/' ]]
[[ $(unzip -p "$daily" start) == new ]]
grep -Fq '[完了] 2 件' "$root/stderr"
grep -Fq '1 件は ZIP に格納されませんでした' "$root/stderr"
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
echo 'OK  当日境界・特殊文字・同一時刻の更新・圧縮中の差し替え・消えた入力・再利用・検索失敗・圧縮失敗・0件・排他'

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
PATH="$root/partial:$PATH" run_case perf 23
cmp "$front" "$root/front.zip"
ln -s "$root/front.zip" "$logs/front/logs/a b/perf/link"
run_case perf 1
grep -Fq 'シンボリックリンク' "$root/stderr"
cmp "$front" "$root/front.zip"
mv "$logs/front/logs/a b" "$root/previous-perf"
cp -p "$back" "$root/back.zip"
sleep 1
run_case perf 12
cmp "$front" "$root/front.zip"
# フロントが0件でもバックは収集し、最後に終了コード 12 を返す。
grep -Fq '[バック 完了]' "$root/stderr"
grep -Fq 'バック性能計測ファイル収集処理が正常に終了しました。' "$root/stdout"
[[ $(grep -cF 'フロント性能計測ファイル収集処理が正常に完了しました。' "$root/stdout") == 0 ]]
grep -Fq 'perf がない区分: フロント' "$root/stderr"
[[ $(stat -c %Y "$back") -gt $(stat -c %Y "$root/back.zip") ]]
unzip -tqq "$back"
mv "$logs/back/logs/xy" "$root/previous-back"
run_case perf 12
grep -Fq 'perf がない区分: フロント バック' "$root/stderr"
cmp "$front" "$root/front.zip"
mv "$root/previous-back" "$logs/back/logs/xy"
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

# ここからは日付・期間の指定。引数を付けた回が、引数なしの保存先を変えないことも確かめる。
# file_at 日付 first|last パス（その日の 0 時ちょうど、または翌日 0 時の 1 ns 前に更新されたファイルを作る）
file_at() {
    local at
    at=$(date -d "$1" +%s)
    if [[ $2 == last ]]; then at="$(( $(date -d "$1 +1 day" +%s) - 1 )).999999999"; fi
    mkdir -p -- "$(dirname -- "$logs/$3")"
    printf '%s' "$3" > "$logs/$3"
    touch -d "@$at" -- "$logs/$3"
}
members() { unzip -Z1 "$1" | sort | tr '\n' '/'; }
snapshot() { command -p find "$home" -printf '%p %i %s %T@ %C@\n' | sort; }
mv "$logs" "$root/previous-date"
mkdir "$logs"
cp "$daily" "$root/before.zip"
yesterday=$(date -d "$today -1 day" +%F)
tomorrow=$(date -d "$today +1 day" +%F)

snapshot > "$root/home-before"
rejected() {
    local script
    for script in logs perf; do
        run_case "$script" 2 "$@"
        [[ ! -s $root/stdout ]]
        grep -Fq '使い方: bash output_' "$root/stderr"
    done
}
rejected 2025-12-25
rejected ''
rejected --unknown
rejected --help --date 2025-12-25
rejected -h extra
rejected --date=2025-12-25
rejected --date
rejected --from
rejected --from 2025-12-25 2025-12-26
rejected --date 2025-12-25 --from 2025-12-25
for bad in '' yesterday 20251225 2025-1-1 '2025-12-25 ' '2025-12-25 12:00' \
    2025-02-29 2025-04-31 2025-13-01 2025-00-10 "$tomorrow"; do
    rejected --date "$bad"
    rejected --from "$bad"
done
for script in logs perf; do
    for option in -h --help; do
        run_case "$script" 0 "$option"
        grep -Fq -- '--from YYYY-MM-DD' "$root/stdout"
        [[ ! -s $root/stderr ]]
    done
done
snapshot | cmp "$root/home-before"
echo 'OK  不正な引数・存在しない日付・未来の日付の拒否と、使い方の表示'

# うるう日、月末、年末年始の両端を 1 ns 単位で確かめる。
for day in 2024-02-29 2025-02-28 2025-04-30 2025-12-31 2026-01-01; do
    next=$(date -d "$day +1 day" +%F)
    file_at "$(date -d "$day -1 day" +%F)" last "$day/before"
    file_at "$day" first "$day/first"
    file_at "$day" last "$day/last"
    file_at "$next" first "$day/after"
done
for day in 2024-02-29 2025-02-28 2025-04-30; do
    run_case logs 0 --date "$day"
    [[ $(members "$work/logs_$day.zip") == "$day/first/$day/last/" ]]
    [[ $(stat -c '%a %u' "$work/logs_$day.zip") == "600 $uid" ]]
    grep -Fq "$day に更新された" "$root/stderr"
done
run_case logs 0 --date 2025-12-31
[[ $(members "$work/logs_2025-12-31.zip") == '2025-12-31/first/2025-12-31/last/2026-01-01/before/' ]]
run_case logs 0 --date 2026-01-01
[[ $(members "$work/logs_2026-01-01.zip") == '2025-12-31/after/2026-01-01/first/2026-01-01/last/' ]]
run_case logs 12 --date 2025-07-01
[[ ! -e $work/logs_2025-07-01.zip ]]
cmp "$daily" "$root/before.zip"

file_at "$yesterday" first y-first
file_at "$yesterday" last y-last
file_at "$today" first t-first
file_at "$today" last $'t\nlast'
file_at "$tomorrow" first future
run_case logs 0 --from "$yesterday"
range="$work/logs_${yesterday}_to_$today.zip"
[[ $(unzip -Z1 "$range" | wc -l) == 4 ]]
grep -Fq "$yesterday から $today までに更新された" "$root/stderr"
run_case logs 0 --from 2025-12-31
[[ $(unzip -Z1 "$work/logs_2025-12-31_to_$today.zip" | wc -l) == 11 ]]
[[ $(unzip -Z1 "$work/logs_2025-12-31_to_$today.zip" | grep -cE 'future|2025-12-31/before|2024-') == 0 ]]
cmp "$daily" "$root/before.zip"
# 当日を指定した回は、引数なしと同じファイルを日付入りの別名で保存する。
run_case logs 0
[[ $(unzip -Z1 "$daily" | wc -l) == 2 ]]
cp -p "$daily" "$root/before.zip"
for option in --date --from; do
    rm -f -- "$work/logs_$today.zip"
    run_case logs 0 "$option" "$today"
    [[ $(members "$work/logs_$today.zip") == "$(members "$daily")" ]]
done
[[ ! -e $work/logs_${today}_to_$today.zip ]]
cmp "$daily" "$root/before.zip"
# 変更がなければ日付指定の回も前回のZIPを使い、過去の日付のまま差し替えた入力は作り直す。
sleep 1
run_case logs 0 --date 2025-04-30
inode=$(stat -c %i "$work/logs_2025-04-30.zip")
run_case logs 0 --date 2025-04-30
grep -Fq '変更がない' "$root/stderr"
[[ $(stat -c %i "$work/logs_2025-04-30.zip") == "$inode" ]]
printf '2025-04-30/FIRST' > "$logs/2025-04-30/first"
touch -d "@$(date -d 2025-04-30 +%s)" "$logs/2025-04-30/first"
run_case logs 0 --date 2025-04-30
[[ $(unzip -p "$work/logs_2025-04-30.zip" 2025-04-30/first) == 2025-04-30/FIRST ]]
echo 'OK  ログの日付指定・期間指定・うるう日・月末・年末年始・当日指定・当日ZIPの保護'

day=2025-12-31
mv "$logs" "$root/previous-logs"
file_at "$day" first front/logs/mixed/perf/first.csv
file_at "$day" last 'front/logs/mixed/perf/s u b/last .csv'
file_at 2026-01-01 first front/logs/mixed/perf/after.csv
file_at 2025-12-30 last front/logs/mixed/perf/before.csv
file_at "$today" first front/logs/mixed/perf/today.csv
file_at "$day" first front/logs/mixed/perf/$'new\nline.csv'
file_at "$day" first front/logs/mixed/outside.csv
file_at "$day" first front/logs/stale/perf/old.csv
file_at "$today" first front/logs/append/perf/deep/append.csv
file_at "$day" first front/logs/removed/perf/old.csv
file_at "$tomorrow" first front/logs/future/perf/future.csv
file_at "$day" first back/logs/stale/perf/old.csv
mkdir "$logs/front/logs/mixed/perf/empty"
# 作成時に当日になったディレクトリの更新日時を過去に戻す。removed だけは、当日ファイルを消した直後の状態にする。
command -p find "$logs" -depth -type d -exec touch -d "@$(date -d "$day" +%s)" {} +
touch -d "@$start" "$logs/front/logs/removed/perf"
rm -rf -- "$work/front" "$work/back" "$front"
cp -p "$back" "$root/back.zip"

# 引数なし: 当日更新された perf だけを、過去のファイルや空ディレクトリも含めてディレクトリごと収集する。
run_case perf 12
[[ $(members "$front") == front_logs_append_perf.zip/front_logs_mixed_perf.zip/front_logs_removed_perf.zip/ ]]
[[ $(unzip -Z1 "$work/front/front_logs_mixed_perf.zip" | wc -l) == 9 ]]
# pipefail の下では grep -q の早期終了で unzip が SIGPIPE を受けることがある。
unzip -Z1 "$work/front/front_logs_mixed_perf.zip" | grep -Fx front/logs/mixed/perf/empty/ > /dev/null
grep -Fq "back/logs 以下に、$today に更新された perf ディレクトリがない" "$root/stderr"
grep -Fq '対象の perf がない区分: バック' "$root/stderr"
printf '%s\n' front/logs/{append,mixed,removed}/perf > "$root/expected"
grep -x 'front/logs/[a-z]*/perf' "$root/stdout" | sort | cmp "$root/expected"
cmp "$back" "$root/back.zip"
cp -p "$front" "$root/front.zip"
cp -p "$work/front/front_logs_mixed_perf.zip" "$root/mixed.zip"

# --date: 指定日に更新された通常ファイルだけを、日付入りの保存先に収集する。
run_case perf 0 --date "$day"
dated="$home/front_perf_$day.zip"
[[ $(members "$dated") == front_logs_mixed_perf.zip/front_logs_removed_perf.zip/front_logs_stale_perf.zip/ ]]
[[ $(members "$home/back_perf_$day.zip") == back_logs_stale_perf.zip/ ]]
[[ $(stat -c '%a %u' "$dated") == "600 $uid" ]]
inner="$work/front/$day/front_logs_mixed_perf.zip"
unzip -p "$dated" front_logs_mixed_perf.zip | cmp "$inner"
[[ $(unzip -Z1 "$inner" | wc -l) == 3 ]]
[[ $(unzip -p "$inner" front/logs/mixed/perf/first.csv) == front/logs/mixed/perf/first.csv ]]
[[ $(unzip -p "$inner" 'front/logs/mixed/perf/s u b/last .csv') == 'front/logs/mixed/perf/s u b/last .csv' ]]
unzip -p "$inner" | grep -Fx 'line.csv' > /dev/null
[[ $(unzip -Z1 "$inner" | grep -cE '/$|before|after|today|outside') == 0 ]]

# --from: 指定日から当日までの通常ファイルを収集し、翌日以降の時刻のものは除く。
run_case perf 0 --from "$day"
range="$home/front_perf_${day}_to_$today.zip"
[[ $(members "$range") == front_logs_append_perf.zip/front_logs_mixed_perf.zip/front_logs_removed_perf.zip/front_logs_stale_perf.zip/ ]]
[[ $(unzip -Z1 "$work/front/${day}_to_$today/front_logs_mixed_perf.zip" | wc -l) == 5 ]]
# 当日を指定した回は、ディレクトリごとではなく当日の通常ファイルだけになる。
run_case perf 12 --date "$today"
[[ $(members "$home/front_perf_$today.zip") == front_logs_append_perf.zip/front_logs_mixed_perf.zip/ ]]
[[ $(unzip -Z1 "$work/front/$today/front_logs_mixed_perf.zip") == front/logs/mixed/perf/today.csv ]]
[[ ! -e $home/back_perf_$today.zip && ! -e $work/back/$today ]]
run_case perf 12 --date 2025-07-01
[[ ! -e $home/front_perf_2025-07-01.zip && ! -e $work/front/2025-07-01 ]]
cmp "$front" "$root/front.zip"
cmp "$back" "$root/back.zip"
cmp "$work/front/front_logs_mixed_perf.zip" "$root/mixed.zip"
[[ $(command -p find "$work/front" -maxdepth 1 -name '*.zip' | wc -l) == 3 ]]

# 一覧の作成後に消えたファイルは除外し、圧縮の失敗やリンクの保存先では前回のZIPを残す。
vanish_before_zip front/logs/mixed/perf/first.csv
PATH="$root/vanish:$PATH" run_case perf 0 --date "$day"
[[ $(unzip -Z1 "$inner" | wc -l) == 2 ]]
cp -p "$dated" "$root/dated.zip"
PATH="$root/bin:$PATH" run_case perf 18 --date "$day"
cmp "$dated" "$root/dated.zip"
mv "$work/front/$day" "$root/dated-dir"
ln -s "$root/dated-dir" "$work/front/$day"
run_case perf 1 --date "$day"
grep -Fq '保存先がシンボリックリンク' "$root/stderr"
cmp "$dated" "$root/dated.zip"
echo 'OK  perf の当日ディレクトリ・日付指定・期間指定・保存先の分離・消えた入力・圧縮失敗・リンク'

# 通常名と改行を含む名前は zip に別々に渡される。片方がすべて消えても他方を残す。
mv "$logs" "$root/previous-rotation"
file_at "$day" first plain
file_at "$day" first $'special\nname'
rotated="$work/logs_$day.zip"
vanish_before_zip plain
PATH="$root/vanish:$PATH" run_case logs 0 --date "$day"
[[ $(unzip -p "$rotated") == $'special\nname' ]]
grep -Fq '[完了] 1 件' "$root/stderr"
cp "$rotated" "$root/rotated.zip"
# xargs 経由の失敗は対象0件と区別し、以前のZIPを残す。
PATH="$root/bin:$PATH" run_case logs 123 --date "$day"
cmp "$rotated" "$root/rotated.zip"
file_at "$day" first plain
vanish_before_zip $'special\nname'
PATH="$root/vanish:$PATH" run_case logs 0 --date "$day"
[[ $(members "$rotated") == plain/ ]]
cp "$rotated" "$root/rotated.zip"
vanish_before_zip plain
PATH="$root/vanish:$PATH" run_case logs 12 --date "$day"
cmp "$rotated" "$root/rotated.zip"
grep -Fq '更新しません' "$root/stderr"

# 日付指定時に perf 1か所の全ファイルが消えても、同じ区分の残りと反対側を保存する。
mv "$work/front/$day" "$root/previous-link"
file_at "$day" first front/logs/rotate/perf/gone
file_at "$day" first front/logs/keep/perf/inside/perf/data
file_at "$day" first back/logs/keep/perf/data
vanish_before_zip front/logs/rotate/perf/gone
PATH="$root/vanish:$PATH" run_case perf 0 --date "$day"
[[ $(members "$dated") == front_logs_keep_perf.zip/front_logs_keep_perf_inside_perf.zip/ ]]
grep -Fq '[フロント 完了] 2 件' "$root/stderr"
for name in front_logs_keep_perf.zip front_logs_keep_perf_inside_perf.zip; do
    [[ $(members "$work/front/$day/$name") == front/logs/keep/perf/inside/perf/data/ ]]
done
cp "$dated" "$root/kept.zip"
file_at "$day" first back/logs/keep/perf/added
vanish_before_zip front/logs/keep/perf/inside/perf/data
PATH="$root/vanish:$PATH" run_case perf 12 --date "$day"
cmp "$dated" "$root/kept.zip"
grep -Fq '[バック 完了]' "$root/stderr"
[[ $(members "$work/back/$day/back_logs_keep_perf.zip") == back/logs/keep/perf/added/back/logs/keep/perf/data/ ]]
echo 'OK  ローテーション後の格納件数、残ったファイルの保存、区分全体が0件になった場合の扱い'

# perf が連続して入れ子になっていても、深い階層の更新は親の perf にも反映する。
file_at "$today" first front/logs/nest/perf/perf/sub/current
file_at "$today" first back/logs/keep/perf/current
command -p find "$logs" -depth -type d -exec touch -d "@$(date -d "$day" +%s)" {} +
run_case perf 0
[[ $(members "$front") == front_logs_nest_perf.zip/front_logs_nest_perf_perf.zip/ ]]
[[ $(members "$back") == back_logs_keep_perf.zip/ ]]
cp "$front" "$root/nested.zip"
mv "$logs/front" "$root/outside"
ln -s "$root/outside" "$logs/front"
run_case perf 1
grep -Fq 'シンボリックリンク' "$root/stderr"
cmp "$front" "$root/nested.zip"
echo 'OK  入れ子の perf の更新判定と検索開始パスのリンク拒否'

# 空の一覧や、区切り行と同じ文字を含むファイル名で隣の perf と混ざらないこと。
mv "$logs" "$root/previous-groups"
day=2025-08-01
mkdir -p "$logs/front/logs/"{empty1,empty2}/perf
file_at "$day" first front/logs/one/perf/outer
special=$'front/logs/one/perf/inner/perf/a\n#\nb'
file_at "$day" first "$special"
file_at "$day" first 'front/logs/two/perf/#'
file_at "$day" first $'back/logs/only/perf/only\r'
run_case perf 0 --date "$day"
dated="$home/front_perf_$day.zip"
[[ $(members "$dated") == front_logs_one_perf.zip/front_logs_one_perf_inner_perf.zip/front_logs_two_perf.zip/ ]]
[[ $(unzip -p "$work/front/$day/front_logs_one_perf.zip") == "front/logs/one/perf/outer$special" ]]
[[ $(unzip -p "$work/front/$day/front_logs_one_perf_inner_perf.zip") == "$special" ]]
[[ $(unzip -p "$work/front/$day/front_logs_two_perf.zip") == 'front/logs/two/perf/#' ]]
[[ $(unzip -p "$work/back/$day/back_logs_only_perf.zip") == $'back/logs/only/perf/only\r' ]]
cp "$dated" "$root/grouped.zip"
mkdir "$root/split-fail"
printf '#!/bin/bash\nexit 19\n' > "$root/split-fail/csplit"
chmod +x "$root/split-fail/csplit"
PATH="$root/split-fail:$PATH" run_case perf 19 --date "$day"
cmp "$dated" "$root/grouped.zip"
echo 'OK  一覧を分割した際の格納先、空の一覧、区切り文字を含む名前、分割時のエラー'

# 夏時間の開始日と終了日は長さが異なる。現地時刻で翌日0時の直前までが対象。
mv "$logs" "$root/previous-dst"
export TZ='EST5EDT,M3.2.0,M11.1.0'
for day in 2025-03-09 2025-11-02; do
    file_at "$day" first "$day/first"
    file_at "$day" last "$day/last"
    file_at "$(date -d "$day +1 day" +%F)" first "$day/after"
    run_case logs 0 --date "$day"
    [[ $(members "$work/logs_$day.zip") == "$day/first/$day/last/" ]]
done
echo 'OK  夏時間が始まる日と終わる日の境界'
