#!/bin/bash
set -euo pipefail
# 環境変数の -m などで、収集後に原本が削除されるのを防ぐ。
unset ZIP ZIPOPT

readonly owner=spfai001
readonly work=/home/spfai001/work
stage=
phase=準備
SECONDS=0

# 進捗は標準エラーだけに表示する。工程が変わらない間も経過時間を知らせる。
heartbeat() {
    local message='' interval=30
    if [[ -t 2 ]]; then interval=5; fi
    while :; do
        if IFS= read -r -t "$interval" message; then
            phase=$message
        elif (( $? > 128 )); then
            printf '  … 処理中  %s（%d秒経過）\n' "$phase" "$SECONDS" >&2
        else
            break
        fi
    done
}

progress() {
    phase=$1
    printf '[%4d秒] %s\n' "$SECONDS" "$phase" >&2
    printf '%s\n' "$phase" >&8
}

cleanup() {
    local status=$?
    exec 8>&-
    wait "$ticker" || true
    if [[ -n $stage ]]; then
        rm -rf -- "$stage" || status=1
    fi
    if (( status != 0 )); then
        printf '[失敗] %s（終了コード %d、%d秒経過）\n' "$phase" "$status" "$SECONDS" >&2
    fi
    exit "$status"
}

usage() {
    cat <<USAGE
使い方: bash ${0##*/} [--date YYYY-MM-DD | --from YYYY-MM-DD]

  引数なし            当日更新された通常ファイルを収集する
                      保存先: $work/logs_today.zip
  --date YYYY-MM-DD   指定日に更新された通常ファイルだけを収集する
                      保存先: $work/logs_指定日.zip
  --from YYYY-MM-DD   指定日から当日までに更新された通常ファイルを収集する
                      保存先: $work/logs_指定日_to_当日.zip
  -h, --help          この説明を表示する

更新日は、ファイルの最終更新日時（mtime）と実行環境のタイムゾーンで判定する。
USAGE
}

# 指定できる日付は YYYY-MM-DD だけ。yesterday などの相対指定や 2026-02-30 のような存在しない日付は拒否する。
reject() {
    printf '[失敗] %s\n\n' "$1" >&2
    usage >&2
    exit 2
}

# 対象は first の 0 時から last の 24 時直前まで。実行中に日付が変わっても範囲は動かさない。
printf -v today '%(%F)T' -1
first=$today
last=$today
tag=
if (( $# > 0 )); then
    case $1 in
        -h | --help) usage; exit 0 ;;
        --date | --from) ;;
        *) reject "使えない引数です: $1" ;;
    esac
    if (( $# != 2 )); then
        reject '--date か --from のどちらか一方に、日付を1つだけ指定してください。'
    fi
    first=$2
    if [[ ! $first =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ || $(date -d "$first" +%F 2> /dev/null) != "$first" ]]; then
        reject "日付が正しくありません: $first（YYYY-MM-DD 形式の実在する日付を指定してください）"
    fi
    if [[ $first > $today ]]; then
        reject "未来の日付は指定できません: $first（当日は $today）"
    fi
    if [[ $1 == --date ]]; then last=$first; fi
    tag=$first
    if [[ $first != "$last" ]]; then tag="${first}_to_$last"; fi
fi
span="$first に"
if [[ $first != "$last" ]]; then span="$first から $last までに"; fi
# -newermt は「より後」。両端を 1 ns 戻し、開始日 0 時以上・終了日の翌日 0 時未満にする。
period=(-newermt "$first -0.000000001 sec" ! -newermt "$last +1 day -0.000000001 sec")
# 引数を付けたときは日付入りの別名にし、当日分の logs_today.zip を上書きしない。
readonly output="$work/logs_${tag:-today}.zip"

echo "ログ収集処理を開始します"
exec 8> >(heartbeat)
ticker=$!
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

progress '[1/4] ログの保存先を確認しています'
cd /mnt/logs
[[ -d $work ]] || mkdir -p -- "$work"
if [[ -L $work ]]; then
    printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$work" >&2
    exit 1
fi
exec 9< "$work"
if ! flock -n 9; then
    printf '保存先をロックできません。ログ収集の重複実行を確認してください。\n' >&2
    exit 1
fi
stage=$(mktemp -d "$work/.logs.XXXXXXXX")
pending="$stage/${output##*/}"

# zip -FS は更新日時とサイズが一致すると旧データを使う。前回の検索開始と同じ秒以降に
# 状態が変わった入力があれば、更新日時を戻した同サイズの差し替えも含めて作り直す。
# 前回ZIPの更新日時には、そのZIPを作った回の検索開始時刻を記録している。
check_changes=(-true)
if [[ -f $output && ! -L $output ]]; then
    previous=$(stat -c '%Y %a %U' "$output")
    if [[ ${previous#* } == "600 $owner" ]]; then
        cutoff=${previous%% *}
        check_changes=( \( -newerct "@$((cutoff - 1)).999999999" -fprintf "$stage/changed" x -o -true \) )
    fi
fi

progress "[2/4] ${span}更新されたファイルを /mnt/logs から検索しています"
# 圧縮中に書き換わった入力を次回に検出できるよう、ZIP完成時刻ではなく検索開始時刻を残す。
printf -v started '%(%s)T' -1
# zip -@ は行単位なので、改行・復帰文字を含むパスは NUL 区切りで別に渡す。
# zip には -MM を付けない。検索後にローテーションで消えた入力は警告なしに除外し、
# 読み取れない入力は従来どおり終了コード 18 で失敗させる。
find . -type f "${period[@]}" "${check_changes[@]}" \
    \( -path $'*[\r\n]*' -fprint0 "$stage/special" -o -print \) > "$stage/files"
count=$(wc -l < "$stage/files")
if [[ -s $stage/special ]]; then
    extra=$(tr -cd '\0' < "$stage/special" | wc -c)
    count=$((count + extra))
fi
if (( count == 0 )); then
    printf '対象が0件のため、%s は更新しません。\n' "$output" >&2
    exit 12
fi

unchanged=false
if [[ -e $stage/changed && ! -s $stage/changed && ! -s $stage/special ]]; then
    progress "[3/4] $count 件を前回のZIPと照合しています"
    zip -q -nw -y -FS "$output" --out "$pending" -@ < "$stage/files"
    # Info-ZIP は -FS で変更がないと --out のファイルを生成しない。
    if [[ ! -e $pending ]]; then unchanged=true; fi
else
    progress "[3/4] $count 件を ${output##*/} に圧縮しています"
    if [[ -s $stage/files ]]; then
        zip -q -nw -y "$pending" -@ < "$stage/files"
    fi
    if [[ -s $stage/special ]]; then
        xargs -0 zip -q -nw -y "$pending" < "$stage/special"
    fi
fi

if [[ $unchanged == true ]]; then
    progress '[4/4] 変更がないため、前回のZIPをそのまま使用します'
    bytes=$(stat -c %s "$output")
else
    progress '[4/4] 所有者とアクセス権を設定して保存しています'
    touch -d "@$started" -- "$pending"
    chmod 600 "$pending"
    chown -h "$owner" "$work" "$pending"
    bytes=$(stat -c %s "$pending")
    mv -fT -- "$pending" "$output"
fi
progress "[完了] $count 件・$bytes バイト  $output"
echo "ログ収集処理を終了します"
