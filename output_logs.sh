#!/bin/bash
set -euo pipefail

echo "ログ収集処理を開始します"

cd /mnt/logs
find . -type f \
-daystart -mtime 0 \
! -newermt "$(date -d tomorrow +%F)" \
-print | \
zip -q -FS /home/spfai001/work/logs_today.zip -@

chown -R spfai001 /home/spfai001/work
chown spfai001 /home/spfai001/work/logs_today.zip
chmod 600 /home/spfai001/work/logs_today.zip

echo "ログ収集処理を終了します"