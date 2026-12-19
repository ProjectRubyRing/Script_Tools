#!/bin/bash
set -euo pipefail
# 環境変数の -m などで、収集後に原本が削除されるのを防ぐ。
unset ZIP ZIPOPT

readonly owner=spfai001
readonly work=/home/spfai001/work
readonly output="$work/logs_today.zip"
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
printf -v today '%(%F)T' -1
pending="$stage/logs_today.zip"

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

progress "[2/4] $today に更新されたファイルを /mnt/logs から検索しています"
# 圧縮中に書き換わった入力を次回に検出できるよう、ZIP完成時刻ではなく検索開始時刻を残す。
printf -v started '%(%s)T' -1
# -newermt は「より後」。両端を 1 ns 戻し、当日 0 時以上・翌日 0 時未満にする。
# zip -@ は行単位なので、改行・復帰文字を含むパスは NUL 区切りで別に渡す。
# zip には -MM を付けない。検索後にローテーションで消えた入力は警告なしに除外し、
# 読み取れない入力は従来どおり終了コード 18 で失敗させる。
find . -type f -newermt "$today -0.000000001 sec" ! -newermt "$today +1 day -0.000000001 sec" \
    "${check_changes[@]}" \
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
    progress "[3/4] $count 件を logs_today.zip に圧縮しています"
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
