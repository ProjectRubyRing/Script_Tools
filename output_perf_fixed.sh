#!/bin/bash
set -euo pipefail
# 環境変数の -m などで、収集後に原本が削除されるのを防ぐ。
unset ZIP ZIPOPT

readonly owner=spfai001
readonly home=/home/spfai001
readonly work="$home/work"
stage=
phase=準備
# 対象の perf が見つからなかった区分。もう一方の区分は収集を続け、最後に終了コード 12 を返す。
empty=()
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

prepare_dir() {
    mkdir -p -- "$1"
    if [[ -L $1 ]]; then
        printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$1" >&2
        exit 1
    fi
}

collect() {
    local side=$1 label=$2
    # 日付を指定した回は保存先を分け、引数なしで作ったディレクトリ全体のZIPを上書きしない。
    local dest="$work/$side${tag:+/$tag}" batch="$stage/$side" archive="${side}_perf_${tag:-all}.zip"
    local dir name display bytes total list index=0
    local -a names=()
    local -A sources=()

    progress "[$label 1/4] $side/logs 以下から、${scope}を検索しています"
    cd /mnt/logs
    prepare_dir "$work/$side"
    mkdir -p -- "$batch"
    # zip -r にリンク先をたどらせない。
    find "$side/logs" \
        \( -type d -name perf -fprint0 "$stage/dirs" \) -o \
        \( -type l -path '*/perf/*' -fprint0 "$stage/links" -quit \)
    if [[ -s $stage/links ]]; then
        IFS= read -r -d '' dir < "$stage/links"
        printf 'perf 内にシンボリックリンクがあります。収集範囲を確認してください。%q\n' "$dir" >&2
        exit 1
    fi
    while IFS= read -r -d '' dir; do
        name="${dir//\//_}.zip"
        if [[ -n ${sources[$name]+set} ]]; then
            printf 'ZIP名が重複します。%q と %q がともに %q になります。\n' \
                "${sources[$name]}" "$dir" "$name" >&2
            exit 1
        fi
        sources[$name]=$dir
        list="$stage/$side.$(( ${#names[@]} + 1 ))"
        if [[ -z $tag ]]; then
            # 既存ファイルへの追記ではディレクトリの更新日時が変わらないため、配下も含めて判定する。
            find "$dir" \( -type d -o -type f \) "${period[@]}" -print -quit > "$list.files"
        else
            # zip -@ は行単位なので、改行・復帰文字を含むパスは NUL 区切りで別に渡す。
            find "$dir" -type f "${period[@]}" \
                \( -path $'*[\r\n]*' -fprint0 "$list.special" -o -print \) > "$list.files"
        fi
        if [[ -s $list.files || -s $list.special ]]; then
            names+=("$name")
            printf '%s\n' "$dir"
        fi
    done < "$stage/dirs"
    total=${#names[@]}
    if (( total == 0 )); then
        printf '%s/logs 以下に、%sがないため、%s は更新しません。\n' "$side" "$scope" "$archive" >&2
        empty+=("$label")
        return 0
    fi
    prepare_dir "$dest"

    for name in "${names[@]}"; do
        index=$((index + 1))
        dir=${sources[$name]}
        printf -v display '%q' "$dir"
        progress "[$label 2/4] 個別圧縮 $index/$total  $display"
        if [[ -z $tag ]]; then
            zip -MM -nw -y -r "$batch/$name" "$dir"
            continue
        fi
        # 一覧の作成後にローテーションなどで消えたファイルを除外するため、-MM は付けない。
        list="$stage/$side.$index"
        if [[ -s $list.files ]]; then
            zip -nw -y "$batch/$name" -@ < "$list.files"
        fi
        if [[ -s $list.special ]]; then
            xargs -0 zip -nw -y "$batch/$name" < "$list.special"
        fi
    done

    # 今回の個別 ZIP だけを、従来の *.zip と同じ名前順で格納する。
    progress "[$label 3/4] $total 件を $archive にまとめています"
    ls -lh "$batch"
    cd "$batch"
    # 一覧はまとめて渡し、引数長の上限を超える場合だけ xargs に分割させる。
    printf '%s\0' *.zip > "$stage/members"
    xargs -0 zip -MM -nw "$stage/$archive" < "$stage/members"

    progress "[$label 4/4] 所有者とアクセス権を設定して保存しています"
    chmod 600 "$stage/$archive"
    xargs -0 chown -h "$owner" "$work" "$work/$side" "$dest" "$stage/$archive" < "$stage/members"
    bytes=$(stat -c %s "$stage/$archive")
    xargs -0 mv -f -t "$dest" -- < "$stage/members"
    cd /mnt/logs
    mv -fT -- "$stage/$archive" "$home/$archive"
    progress "[$label 完了] $total 件・$bytes バイト  $home/$archive"
}

usage() {
    cat <<USAGE
使い方: bash ${0##*/} [--date YYYY-MM-DD | --from YYYY-MM-DD]

  引数なし            当日更新された perf ディレクトリを、ディレクトリごと収集する
                      保存先: $home/{front,back}_perf_all.zip
  --date YYYY-MM-DD   perf 内の、指定日に更新された通常ファイルだけを収集する
                      保存先: $home/{front,back}_perf_指定日.zip
  --from YYYY-MM-DD   perf 内の、指定日から当日までに更新された通常ファイルを収集する
                      保存先: $home/{front,back}_perf_指定日_to_当日.zip
  -h, --help          この説明を表示する

更新日は、ファイルの最終更新日時（mtime）と実行環境のタイムゾーンで判定する。
引数なしでは、perf 自身か配下のファイル・ディレクトリのどれかが当日更新されていれば対象にする。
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
scope="${span}更新された perf ディレクトリ"
if [[ -n $tag ]]; then scope="perf 内の ${span}更新されたファイル"; fi

echo "フロント性能計測ファイル収集処理を開始します"
exec 8> >(heartbeat)
ticker=$!
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

progress '[準備] 性能計測ファイルの保存先を確認しています'
[[ -d $work ]] || mkdir -p -- "$work"
if [[ -L $work ]]; then
    printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$work" >&2
    exit 1
fi
exec 9< "$home"
if ! flock -n 9; then
    printf '保存先をロックできません。性能計測の重複実行を確認してください。\n' >&2
    exit 1
fi
stage=$(mktemp -d "$home/.perf.XXXXXXXX")

collect front フロント
if (( ${#empty[@]} == 0 )); then
    echo "フロント性能計測ファイル収集処理が正常に完了しました。"
fi
echo "バック性能計測ファイル収集処理を開始します。"
collect back バック
if [[ ${empty[*]-} != *バック* ]]; then
    echo "バック性能計測ファイル収集処理が正常に終了しました。"
fi
if (( ${#empty[@]} > 0 )); then
    progress "[対象0件] 対象の perf がない区分: ${empty[*]}"
    exit 12
fi
