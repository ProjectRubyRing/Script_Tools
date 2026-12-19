#!/bin/bash
set -euo pipefail

echo "フロント性能計測ファイル収集処理を開始します"

cd /mnt/logs
find front/logs -type d -name "perf"
mkdir -p /home/spfai001/work/front

for d in $(find front/logs -type d -name "perf"); do
    zip_name=$(echo "$d" | sed 's|/|_|g')
    zip -FS -r "/home/spfai001/work/front/${zip_name}.zip" "$d"
done

ls -lh /home/spfai001/work/front
cd /home/spfai001/work/front
zip -FS -r /home/spfai001/front_perf_all.zip *.zip

chown -R spfai001 /home/spfai001/work
chown spfai001 /home/spfai001/front_perf_all.zip
chmod 600 /home/spfai001/front_perf_all.zip

echo "フロント性能計測ファイル収集処理が正常に完了しました。"

echo "バック性能計測ファイル収集処理を開始します。"

cd /mnt/logs
find back/logs -type d -name "perf"
mkdir -p /home/spfai001/work/back

for d in $(find back/logs -type d -name "perf"); do
    zip_name=$(echo "$d" | sed 's|/|_|g')
    zip -FS -r "/home/spfai001/work/back/${zip_name}.zip" "$d"
done

ls -lh /home/spfai001/work/back
cd /home/spfai001/work/back
zip -FS -r /home/spfai001/back_perf_all.zip *.zip

chown -R spfai001 /home/spfai001/work
chown spfai001 /home/spfai001/back_perf_all.zip
chmod 600 /home/spfai001/back_perf_all.zip

echo "バック性能計測ファイル収集処理が正常に終了しました。"