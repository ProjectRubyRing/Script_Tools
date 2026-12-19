#!/bin/bash
set -euo pipefail
# 環境変数の -m などで、収集後に原本が削除されるのを防ぐ。
unset ZIP ZIPOPT

readonly owner=spfai001
readonly home=/home/spfai001
readonly work="$home/work"
stage=
phase=準備
# perf が見つからなかった区分。もう一方の区分は収集を続け、最後に終了コード 12 を返す。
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

collect() {
    local side=$1 label=$2
    local dest="$work/$side" batch="$stage/$side" archive="${side}_perf_all.zip"
    local dir name display bytes total index=0
    local -a names=()
    local -A sources=()

    progress "[$label 1/4] $side/logs 以下の perf を検索しています"
    cd /mnt/logs
    mkdir -p -- "$dest" "$batch"
    if [[ -L $dest ]]; then
        printf '保存先がシンボリックリンクです。%s を確認してください。\n' "$dest" >&2
        exit 1
    fi
    # 表示用と処理用の一覧を一度の探索で生成。zip -r にリンク先をたどらせない。
    find "$side/logs" \
        \( -type d -name perf -print -fprint0 "$stage/dirs" \) -o \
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
        names+=("$name")
    done < "$stage/dirs"
    total=${#names[@]}
    if (( total == 0 )); then
        printf '%s/logs に perf がないため、%s は更新しません。\n' "$side" "$archive" >&2
        empty+=("$label")
        return 0
    fi

    for name in "${names[@]}"; do
        index=$((index + 1))
        dir=${sources[$name]}
        printf -v display '%q' "$dir"
        progress "[$label 2/4] 個別圧縮 $index/$total  $display"
        zip -MM -nw -y -r "$batch/$name" "$dir"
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
    xargs -0 chown -h "$owner" "$work" "$dest" "$stage/$archive" < "$stage/members"
    bytes=$(stat -c %s "$stage/$archive")
    xargs -0 mv -f -t "$dest" -- < "$stage/members"
    cd /mnt/logs
    mv -fT -- "$stage/$archive" "$home/$archive"
    progress "[$label 完了] $total 件・$bytes バイト  $home/$archive"
}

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
    progress "[対象0件] perf がない区分: ${empty[*]}"
    exit 12
fi
