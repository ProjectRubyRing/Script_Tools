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

  引数なし            当日に更新された通常ファイルを収集する
                      保存先: $work/logs_today.zip
  --date YYYY-MM-DD   指定日に更新された通常ファイルだけを収集する
                      保存先: $work/logs_指定日.zip
  --from YYYY-MM-DD   指定日から当日までに更新された通常ファイルを収集する
                      保存先: $work/logs_指定日_to_当日.zip
  -h, --help          この説明を表示する

更新日は、ファイルの最終更新日時（mtime）と実行環境のタイムゾーンで判定する。
--from に当日を指定すると、保存先は --date で当日を指定した場合と同じになる。
対象が0件の場合は既存の ZIP を残し、終了コード 12 を返す。
USAGE
}

# 指定できる日付は YYYY-MM-DD だけ。yesterday などの相対指定や 2026-02-30 のような存在しない日付は拒否する。
reject() {
    printf '[失敗] %s\n\n' "$1" >&2
    usage >&2
    exit 2
}

no_files() {
    phase="収集できるファイルが0件のため、$output は更新しません。"
    exit 12
}

# -MM を付けずに、検索後のローテーションで消えた入力を除外する。
# 通常名の入力がすべて消えた場合も、改行などを含む名前の一覧があれば処理を続ける。
zip_regular() {
    local status
    zip -q -nw -y -lf "$stage/zip.log" "$@" -@ < "$stage/files" > "$stage/zip.out" || {
        status=$?
        if (( status != 12 )); then
            cat "$stage/zip.out" >&2
            exit "$status"
        fi
        if [[ ! -s $stage/special ]]; then no_files; fi
    }
}

# 対象は first の 0 時から last の 24 時直前まで。実行中に日付が変わっても範囲は動かさない。
printf -v today '%(%F)T' -1
first=$today
last=$today
tag=
if (( $# > 0 )); then
    case $1 in
        -h | --help)
            if (( $# != 1 )); then reject '使い方を表示する場合は、-h または --help だけを指定してください。'; fi
            usage
            exit 0 ;;
        --date | --from) ;;
        *) reject "未対応の引数です: $1" ;;
    esac
    if (( $# != 2 )); then
        reject '--date か --from のどちらか一方に、日付を1つだけ指定してください。'
    fi
    first=$2
    if [[ ! $first =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ || $(date -d "$first" +%F 2> /dev/null) != "$first" ]]; then
        reject "日付が正しくありません: $first（YYYY-MM-DD 形式の実在する日付を指定してください）"
    fi
    if [[ $first > $today ]]; then
        reject "未来の日付は指定できません: $first（本日は $today です）"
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
if [[ -L $work ]]; then
    printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$work" >&2
    exit 1
fi
[[ -d $work ]] || mkdir -p -- "$work"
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

progress "[2/4] /mnt/logs で、${span}更新されたファイルを検索しています"
# 圧縮中に書き換わった入力を次回に検出できるよう、ZIP完成時刻ではなく検索開始時刻を残す。
printf -v started '%(%s)T' -1
# zip -@ は行単位なので、改行・復帰文字を含むパスは NUL 区切りで別に渡す。
# 検索と同時に1件につき1バイトを数え、件数のための一覧の読み直しを省く。
count=$(LC_ALL=C find . -type f "${period[@]}" "${check_changes[@]}" \
    \( -path $'*[\r\n]*' -fprint0 "$stage/special" -o -fprint "$stage/files" \) -printf x | wc -c)
if (( count == 0 )); then no_files; fi

archive=$pending
if [[ -e $stage/changed && ! -s $stage/changed && ! -s $stage/special ]]; then
    progress "[3/4] $count 件を前回のZIPと照合しています"
    zip_regular -FS "$output" --out "$pending"
    # Info-ZIP は -FS で変更がないと --out のファイルを生成しない。
    if [[ ! -e $pending ]]; then archive=$output; fi
else
    progress "[3/4] 検索で見つかった $count 件を ${output##*/} に圧縮しています"
    if [[ -s $stage/files ]]; then zip_regular "$pending"; fi
    if [[ -s $stage/special ]]; then
        # xargs は子の終了コードを変換するため、対象なし（12）だけは子の中で判定する。
        xargs -0 bash -c 'zip -q -nw -y "$@" || [[ $? == 12 ]]' zip "$pending" < "$stage/special" >&2
    fi
    if [[ ! -f $pending ]]; then no_files; fi
fi

# 通常は zip の集計を使う。複数回に分けて圧縮した場合や件数に差がある場合だけ
# -sf で完成した ZIP を照合し、検索後に消えたファイルを完了件数から除く。
result="$count 件"
if [[ -s $stage/special || ! -s $stage/zip.log || $(< "$stage/zip.log") != *$'\n'"Total $count entries "* ]]; then
    summary=$(LC_ALL=C zip -q -sf "$archive")
    if [[ $summary =~ ^Total\ ([0-9]+)\ entries ]]; then
        stored=${BASH_REMATCH[1]}
        if (( stored < count )); then
            printf '検索時の %d 件のうち、%d 件は ZIP に格納されませんでした。\n' "$count" "$((count - stored))" >&2
        fi
        result="$stored 件"
    else
        result="検索時 $count 件"
    fi
fi
bytes=$(stat -c %s "$archive")
if [[ $archive == "$output" ]]; then
    progress '[4/4] 変更がないため、前回のZIPをそのまま使用します'
else
    progress '[4/4] 所有者とアクセス権を設定して保存しています'
    touch -d "@$started" -- "$pending"
    chmod 600 "$pending"
    chown -h "$owner" "$work" "$pending"
    mv -fT -- "$pending" "$output"
fi
progress "[完了] $result・$bytes バイト  $output"
echo "ログ収集処理を終了します"
