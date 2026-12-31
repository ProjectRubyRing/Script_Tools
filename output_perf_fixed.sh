#!/bin/bash
set -euo pipefail
# 環境変数の -m などで、収集後に原本が削除されるのを防ぐ。
unset ZIP ZIPOPT

readonly owner=spfai001
readonly home=/home/spfai001
readonly work="$home/work"
stage=
phase=準備
# 対象が0件の区分。もう一方の区分は収集を続け、最後に終了コード 12 を返す。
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
    if [[ -L $1 ]]; then
        printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$1" >&2
        exit 1
    fi
    [[ -d $1 ]] || mkdir -p -- "$1"
}

scan_perf() {
    local side=$1 link
    local -a links=( -type l -path '*/perf/*' -fprint0 "$stage/links" -quit )
    # find は検索開始パスの途中にあるリンクをたどるため、先に確認する。
    if [[ -L $side || -L $side/logs ]]; then
        printf '検索開始パスにシンボリックリンクがあります。%s/logs を確認してください。\n' "$side" >&2
        exit 1
    fi
    if [[ -z $tag ]]; then
        # ファイルは親ディレクトリ名だけを出し、同じ場所への連続した更新をまとめる。
        LC_ALL=C find "$side/logs" \
            \( -type d -name perf -fprint0 "$stage/dirs" \) , \
            \( "${links[@]}" \) -o \
            \( -type f -path '*/perf/*' "${period[@]}" -printf '%h\0' \) -o \
            \( -type d \( -name perf -o -path '*/perf/*' \) "${period[@]}" -print0 \) |
            LC_ALL=C uniq -z > "$stage/updated"
    else
        # 最も外側の perf に入るたびに区切りを出す。通常の行は必ず front/ または
        # back/ で始まり、改行・復帰文字を含むパスは別にするため「#」とは衝突しない。
        LC_ALL=C find "$side/logs" \
            \( "${links[@]}" \) -o \
            \( -type d -name perf -fprint0 "$stage/dirs" ! -path '*/perf/*' -printf '#\n' \) -o \
            \( -type f -path '*/perf/*' "${period[@]}" \
                \( -path $'*[\r\n]*' -fprint0 "$stage/special" -o -print \) \) |
            LC_ALL=C csplit -s --suppress-matched -f "$stage/$side." -b '%d.files' - '/^#$/' '{*}'
    fi
    if [[ -s $stage/links ]]; then
        IFS= read -r -d '' link < "$stage/links"
        printf 'perf 内にシンボリックリンクがあります。収集範囲を確認してください。%q\n' "$link" >&2
        exit 1
    fi
}

zip_selected() {
    local archive=$1 list=$2 status
    # 一覧ごとに対象なし（12）だけを許容し、残りのファイルの収集を続ける。
    if [[ -s $list.files ]]; then
        zip -nw -y "$archive" -@ < "$list.files" || {
            status=$?
            if (( status != 12 )); then exit "$status"; fi
        }
    fi
    if [[ -s $list.special ]]; then
        xargs -0 bash -c 'zip -nw -y "$@" || [[ $? == 12 ]]' zip "$archive" < "$list.special"
    fi
}

collect() {
    local side=$1 label=$2
    # 日付を指定した回は保存先を分け、引数なしで作ったディレクトリ全体のZIPを上書きしない。
    local dest="$work/$side${tag:+/$tag}" batch="$stage/$side" archive="${side}_perf_${tag:-all}.zip"
    local dir name display bytes total list path index=0 saved=0
    local -a names=()
    local -A sources=() active=() lists=()

    progress "[$label 1/4] $side/logs 以下から、${scope}を検索しています"
    cd /mnt/logs
    prepare_dir "$work/$side"
    scan_perf "$side"
    if [[ -z $tag ]]; then
        # 入れ子の場合は、更新箇所を含むすべての perf が対象になる。
        while IFS= read -r -d '' path; do
            path+=/
            while [[ $path == */perf/* ]]; do
                path=${path%/perf/*}/
                active[${path}perf]=1
            done
        done < "$stage/updated"
    else
        # csplit の0番は最初の区切りより前の空ファイル。空の perf も番号に含める。
        while IFS= read -r -d '' dir; do
            if [[ $dir != */perf/* ]]; then
                lists[$dir]="$stage/$side.$(( ${#lists[@]} + 1 ))"
            fi
        done < "$stage/dirs"
        while IFS= read -r -d '' path; do
            dir=${path%%/perf/*}/perf
            printf '%s\0' "$path" >> "${lists[$dir]}.special"
        done < "$stage/special"
    fi
    while IFS= read -r -d '' dir; do
        name="${dir//\//_}.zip"
        if [[ -n ${sources[$name]+set} ]]; then
            printf 'ZIP名が重複します。%q と %q がともに %q になります。\n' \
                "${sources[$name]}" "$dir" "$name" >&2
            exit 1
        fi
        sources[$name]=$dir
        if [[ -z $tag ]]; then
            if [[ -z ${active[$dir]+set} ]]; then continue; fi
        else
            # 子の perf は親の一覧にも含まれる。子の個別ZIP用にだけ別途一覧を作る。
            if [[ $dir == */perf/* ]]; then
                list="$stage/$side.nested.${#sources[@]}"
                lists[$dir]=$list
                LC_ALL=C find "$dir" -type f "${period[@]}" \
                    \( -path $'*[\r\n]*' -fprint0 "$list.special" -o -print \) > "$list.files"
            else
                list=${lists[$dir]}
            fi
            if [[ ! -s $list.files && ! -s $list.special ]]; then continue; fi
        fi
        names+=("$name")
        printf '%s\n' "$dir"
    done < "$stage/dirs"
    total=${#names[@]}
    if (( total == 0 )); then
        printf '%s/logs 以下に、%sがないため、%s は更新しません。\n' "$side" "$scope" "$archive" >&2
        empty+=("$label")
        return 0
    fi
    if [[ -n $tag ]]; then prepare_dir "$dest"; fi
    mkdir -- "$batch"

    for name in "${names[@]}"; do
        index=$((index + 1))
        dir=${sources[$name]}
        printf -v display '%q' "$dir"
        progress "[$label 2/4] 個別ZIPを作成しています（$index/$total）  $display"
        if [[ -z $tag ]]; then
            zip -MM -nw -y -r "$batch/$name" "$dir"
        else
            zip_selected "$batch/$name" "${lists[$dir]}"
            if [[ ! -f $batch/$name ]]; then
                printf '検索後に対象ファイルがすべてなくなったため、%s をスキップします。\n' "$display" >&2
                continue
            fi
        fi
        saved=$((saved + 1))
    done
    if (( saved == 0 )); then
        printf '%sの対象ファイルがすべてなくなったため、%s は更新しません。\n' "$label" "$archive" >&2
        empty+=("$label")
        return 0
    fi

    # 今回の個別 ZIP だけを、従来の *.zip と同じ名前順で格納する。
    progress "[$label 3/4] 個別ZIP $saved 件を $archive にまとめています"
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
    progress "[$label 完了] $saved 件・$bytes バイト  $home/$archive"
}

usage() {
    cat <<USAGE
使い方: bash ${0##*/} [--date YYYY-MM-DD | --from YYYY-MM-DD]

  引数なし            当日に更新された perf ディレクトリを配下の全ファイルとともに収集する
                      保存先: $home/{front,back}_perf_all.zip
  --date YYYY-MM-DD   perf 内で指定日に更新された通常ファイルだけを収集する
                      保存先: $home/{front,back}_perf_指定日.zip
  --from YYYY-MM-DD   perf 内で指定日から当日までに更新された通常ファイルを収集する
                      保存先: $home/{front,back}_perf_指定日_to_当日.zip
  -h, --help          この説明を表示する

更新日は、ファイルの最終更新日時（mtime）と実行環境のタイムゾーンで判定する。
引数なしでは、perf 自身か配下のファイル・ディレクトリのどれかが当日更新されていれば対象にする。
--from に当日を指定すると、保存先は --date で当日を指定した場合と同じになる。
対象が0件の区分では既存の ZIP を残す。もう一方の区分も処理した後、終了コード 12 を返す。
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
scope="${span}更新された perf ディレクトリ"
if [[ -n $tag ]]; then scope="perf 内で ${span}更新された通常ファイル"; fi

echo "フロント性能計測ファイル収集処理を開始します"
exec 8> >(heartbeat)
ticker=$!
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

progress '[準備] 性能計測ファイルの保存先を確認しています'
prepare_dir "$work"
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
before_back=${#empty[@]}
collect back バック
if (( ${#empty[@]} == before_back )); then
    echo "バック性能計測ファイル収集処理が正常に終了しました。"
fi
if (( ${#empty[@]} > 0 )); then
    if [[ -z $tag ]]; then
        phase="[対象0件] 対象の perf がない区分: ${empty[*]}"
    else
        phase="[対象0件] 収集できるファイルがない区分: ${empty[*]}"
    fi
    exit 12
fi
