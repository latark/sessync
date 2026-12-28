#!/bin/bash
# Checks sessync, its search, install.sh and uninstall.sh without a real storage: the "storage" is a
# local folder, each "Mac" is a set of folders instead of ~/.claude, ~/.config and ~/.local/state,
# secrets come from the environment. Doesn't touch the Keychain, the real ~/.claude or ~/.local/bin.
# Needs rclone, jq, python3. Most checks read the Russian interface (SESSYNC_LANG=ru), one section
# the English one.
#   tests/run.sh          (KEEP=1 — keep the temporary folder, for debugging)
set -u
here=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/sessync-test.XXXXXX")
[ -n "${KEEP:-}" ] || trap 'rm -rf "$T"' EXIT; echo "T=$T"
export SESSYNC_TEST_REMOTE="$T/s3" SESSYNC_LANG=ru
export SESSYNC_TEST_S3_ACCESS_KEY=test SESSYNC_TEST_S3_SECRET_KEY=test
export SESSYNC_TEST_PASSPHRASE=correct-horse-battery-staple
export SESSYNC_CLAUDE_TMP="$T/claude-tmp"   # sessync forget: Claude Code's temporary folders
unset CLAUDE_CODE_SESSION_ID                 # run from inside Claude Code: not its session
# rclone storage: tests must not read the real ~/.config/rclone/rclone.conf
export RCLONE_CONFIG="$T/rclone-user.conf"; : > "$RCLONE_CONFIG"
mkdir -p "$T/s3/bucket"
fails=0

check() {  # check "description" command… — ok if the command succeeds
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; fails=$((fails + 1)); fi
}
not() { ! "$@"; }
setconf() { mkdir -p "$T/$1/config/sessync"; printf 'BUCKET=%s\n' "$2" > "$T/$1/config/sessync/config"; }
mac() {  # mac A — a "Mac" with default settings
  mkdir -p "$T/$1/projects"
  printf '{"cleanupPeriodDays": 36500}\n' > "$T/$1/settings.json"
  setconf "$1" bucket
}
ss() {  # ss A command… — sessync on "Mac" A
  local m=$1; shift
  CLAUDE_CONFIG_DIR="$T/$m" XDG_CONFIG_HOME="$T/$m/config" XDG_STATE_HOME="$T/$m/state" \
    XDG_CACHE_HOME="$T/$m/cache" SESSYNC_HOST="host$m" "$here/bin/sessync" "$@"
}
run() { ss "$@"; }
has() { local m=$1 pat=$2; shift 2; ss "$m" "$@" 2>&1 | grep -q -- "$pat"; }   # output contains
stf() { echo "$T/$1/state/sessync/$2"; }                                           # state file
at() {  # at A "commands" — with A's storage env (rclone remotes ss:, ssk:)
  CLAUDE_CONFIG_DIR="$T/$1" XDG_CONFIG_HOME="$T/$1/config" XDG_STATE_HOME="$T/$1/state" \
    bash -c "source '$here/bin/sessync' version >/dev/null; load_env && $2"
}
say() {  # say A project id text — append a conversation line to a session
  local f="$T/$1/projects/$2/$3.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '{"type":"user","message":{"role":"user","content":"%s"},"cwd":"/tmp/%s","timestamp":"2026-10-10T10:00:%02dZ","sessionId":"%s"}\n' \
    "$4" "$2" "$((RANDOM % 60))" "$3" >> "$f"
}
lines() { wc -l < "$1" | tr -d ' '; }
contains() { grep -qF -- "$2" "$1"; }
absent() { ! grep -rqF -- "$2" "$1"; }

echo "== Первый Mac загружает, второй получает"
mac A; mac B
for i in 1 2 3 4; do say A -tmp-p1 "s$i" "привет из A номер $i"; done
say A -tmp-p1 s5 "уникальнаяфраза для поиска"
mkdir -p "$T/A/projects/-tmp-p1/memory" && echo "память A" > "$T/A/projects/-tmp-p1/memory/MEMORY.md"
mkdir -p "$T/A/projects/-tmp-p1/s1/tool-results"   # вложения сессий
for i in 1 2 3; do echo "вывод команды $i" > "$T/A/projects/-tmp-p1/s1/tool-results/r$i.txt"; done
echo '{"display":"промпт A","timestamp":1}' > "$T/A/history.jsonl"
echo '{"display":"промпт B","timestamp":2}' > "$T/B/history.jsonl"
check "A: первая синхронизация" run A now
check "в хранилище нет открытого текста" absent "$T/s3" "привет из A"
check "в хранилище нет открытых имён" absent "$T/s3" "-tmp-p1"
check "B: первая синхронизация" run B now
check "B получил сессии" test -f "$T/B/projects/-tmp-p1/s4.jsonl"
check "memory/ не синхронизируется" test ! -e "$T/B/projects/-tmp-p1/memory"
check "B получил вложения сессий" test -f "$T/B/projects/-tmp-p1/s1/tool-results/r3.txt"
check "B: история промптов объединена" contains "$T/B/history.jsonl" "промпт A"
run A now >/dev/null
check "A: история промптов объединена" contains "$T/A/history.jsonl" "промпт B"

echo "== Дописанное на одном Mac приходит на другой"
say B -tmp-p1 s1 "ответ с B"
check "B: отправка" run B now
check "A: получение" run A now
check "A: в s1 две строки" test "$(lines "$T/A/projects/-tmp-p1/s1.jsonl")" = 2
check "без изменений ничего не передаётся" has A 'отправлено файлов 0, получено 0' now

echo "== Одна сессия изменилась на обоих Mac"
say A -tmp-p1 s2 "коротко"
say B -tmp-p1 s2 "длинная версия с другого Mac, она длиннее"
run B now >/dev/null
run A now >/dev/null
check "под основным именем — более длинная версия" contains "$T/A/projects/-tmp-p1/s2.jsonl" "длинная версия"
check "другая версия сохранена копией" contains "$T/A/projects/-tmp-p1/s2.jsonl.conflict1" "коротко"
check "статус показывает конфликт" has A 'Конфликтов: 1' status
check "строка статуса показывает конфликт" has A 'конфликт 1' statusline
check "conflicts --delete убирает копию" run A conflicts --delete
check "копии больше нет" test ! -e "$T/A/projects/-tmp-p1/s2.jsonl.conflict1"

echo "== Защиты"
mac C
before=$(find "$T/s3" -type f | wc -l)
wrongpass() { SESSYNC_TEST_PASSPHRASE=wrong-password-123 ss C now; }
check "C с другим паролем: отказ" not wrongpass
check "C с другим паролем: причина названа" contains "$(stf C error)" "пароль шифрования не тот"
check "C с другим паролем: в хранилище ничего не записано" test "$(find "$T/s3" -type f | wc -l)" = "$before"
check "в контрольном файле — домашняя папка первого Mac" sh -c "$(declare -f at); T='$T' here='$here'; at A 'rclone cat ssk:keycheck' | grep -q '^home /'"
newer() { at A 'printf "cc-sync key check v1\nformat 9\n" | rclone rcat ssk:keycheck 2>/dev/null'; }
check "хранилище в формате новее: отказ" sh -c "$(declare -f at ss newer); T='$T' here='$here'; newer; ! ss A now"
check "хранилище в формате новее: причина названа" contains "$(stf A error)" "новее этой версии"
at A "printf 'cc-sync key check v1\nformat 2\nhome %s\n' \"\$HOME\" | rclone rcat ssk:keycheck 2>/dev/null"
check "после возврата формата — снова работает" run A now

echo "== Срок хранения исправляется сам, удалённое Claude Code возвращается из архива"
printf '{"model": "opus", "cleanupPeriodDays": 30}\n' > "$T/B/settings.json"
rm "$T/B/projects/-tmp-p1/s3.jsonl"   # так Claude Code чистит старые сессии при старте
check "B со сроком 30 дней: синхронизация проходит" run B now
check "срок поднят до 36500, остальное на месте" jq -e '.cleanupPeriodDays == 36500 and .model == "opus"' "$T/B/settings.json"
check "прежний settings.json сохранён" sh -c "ls '$T/B'/settings.json.bak-sessync-* >/dev/null"
check "удалённая сессия вернулась из архива" test -f "$T/B/projects/-tmp-p1/s3.jsonl"
check "в статусе — восстановление" has B 'с восстановлением' status
run A now >/dev/null
check "на другом Mac сессия тоже на месте" test -f "$T/A/projects/-tmp-p1/s3.jsonl"
mkdir -p "$T/D/projects"; setconf D bucket
check "новый Mac без settings.json: синхронизация проходит" run D now
check "новый Mac: срок хранения записан" jq -e '.cleanupPeriodDays == 36500' "$T/D/settings.json"
check "новый Mac: архив скачан" test -f "$T/D/projects/-tmp-p1/s3.jsonl"
mkdir -p "$T/E/projects"; printf '{"cleanupPeriodDays": 36500}\n' > "$T/E/settings.json"
check "E без настроек: отказ" not run E now
check "E: подсказка про setup" contains "$(stf E error)" "sessync setup"
check "выключение" run A off
check "выключено: синхронизация не идёт" has A 'выключена' now
check "выключено: видно в строке статуса" has A 'выкл' statusline
check "включение" run A on
check "строка статуса: время синхронизации" has A '↻' statusline

echo "== Корзина: удалённое хранится TRASH_DAYS и возвращается"
ln -s "$T/A/projects/-tmp-p1/s1.jsonl" "$T/A/projects/-tmp-p1/link.jsonl"   # как ссылки субагентов
run A now >/dev/null; run B now >/dev/null
check "ссылка приходит на другой Mac ссылкой" test -L "$T/B/projects/-tmp-p1/link.jsonl"
rm "$T/A/projects/-tmp-p1/s4.jsonl" "$T/A/projects/-tmp-p1/link.jsonl"
check "A: удаление синхронизируется" run A now
check "удалённая сессия — в корзине" has A 's4.jsonl' trash
run B now >/dev/null
check "на другом Mac она тоже удалена" test ! -e "$T/B/projects/-tmp-p1/s4.jsonl"
check "restore возвращает сессию" run B restore s4.jsonl
check "сессия вернулась целиком" contains "$T/B/projects/-tmp-p1/s4.jsonl" "привет из A номер 4"
check "restore возвращает ссылку ссылкой" sh -c "$(declare -f ss); T='$T' here='$here'; ss B restore link.jsonl && test -L '$T/B/projects/-tmp-p1/link.jsonl'"
check "restore: несуществующего нет" not run B restore нетакого
run B now >/dev/null; run A now >/dev/null
check "вернувшаяся сессия снова на другом Mac" test -f "$T/A/projects/-tmp-p1/s4.jsonl"
say A -tmp-p1 s7 "давно удалённая"
run A now >/dev/null
rm "$T/A/projects/-tmp-p1/s7.jsonl"
past() { SESSYNC_TEST_TODAY=2020-01-01 ss A now; }
check "удаление «в прошлом»" past
check "старая копия в корзине есть" has A 's7.jsonl' trash
run A now >/dev/null   # новый день — очистка корзины
check "копия старше TRASH_DAYS удалена" not has A 's7.jsonl' trash
check "свежая копия осталась" has A 's4.jsonl' trash

echo "== Массовое удаление: синхронизация ждёт решения пользователя"
mkdir -p "$T/s3/bucket2"
for m in F G; do mac $m; setconf $m bucket2; done
for i in 1 2 3 4; do say F -tmp-p2 "d$i" "сессия $i"; done
run F now >/dev/null; run G now >/dev/null
delmany() { rm "$T/F/projects/-tmp-p2/d1.jsonl" "$T/F/projects/-tmp-p2/d2.jsonl" "$T/F/projects/-tmp-p2/d3.jsonl"; }
delmany
check "удалено больше половины: синхронизация остановлена" not run F now
check "в ошибке — подсказка sessync deletes" contains "$(stf F error)" "sessync deletes"
check "deletes показывает, что удалено" has F 'd1.jsonl' deletes
check "deletes --undo" run F deletes --undo
check "удалённое вернулось из хранилища" test -f "$T/F/projects/-tmp-p2/d1.jsonl"
check "ошибки больше нет" test ! -e "$(stf F error)"
delmany
run F now >/dev/null
check "deletes --apply" run F deletes --apply
check "удалённое — в корзине" has F 'd3.jsonl' trash
check "другой Mac тоже спрашивает" not run G now
check "и называет, где удалили" has G 'на другом Mac' deletes
check "другой Mac: deletes --apply" run G deletes --apply
check "на другом Mac удалено" test ! -e "$T/G/projects/-tmp-p2/d1.jsonl" -a -f "$T/G/projects/-tmp-p2/d4.jsonl"
check "deletes без остановки: подтверждать нечего" has G 'нечего' deletes

echo "== Отправляется и получается только дописанное"
mkdir -p "$T/s3/bucket4"
for m in P Q R; do mac $m; setconf $m bucket4; done
segs() { at "$1" "rclone lsf -R --files-only --format sp ss:seg/${2:-projects}" | sort; }
nsegs() { segs "$@" | grep -c .; }
same() { cmp -s "$T/$1/projects/$3" "$T/$2/projects/$3"; }
uplog() { grep 'готово' "$(stf "$1" sync.log)" | tail -1; }
L=-tmp-p4/long.jsonl
pad=$(printf '%0300d' 0)
for i in $(seq 1 200); do say P -tmp-p4 long "строка $i $pad"; done
run P now >/dev/null; run Q now >/dev/null
check "Q получил сессию байт в байт" same P Q $L
check "в хранилище пока только основа, без хвостов" test "$(nsegs P)" = 0
ino=$(stat -f %i "$T/Q/projects/$L")
say P -tmp-p4 long "дописано на P"
run P now >/dev/null
check "дописанное ушло одним хвостом" test "$(nsegs P)" = 1
check "в хвосте — только дописанная строка" test "$(segs P | cut -d';' -f1)" = "$(tail -n1 "$T/P/projects/$L" | wc -c | tr -d ' ')"
check "в журнале — килобайты, а не вся сессия" sh -c "printf '%s' \"\$1\" | grep -q 'отправлено 1 (1 КБ), получено 0 (0 КБ)'" _ "$(uplog P)"
run Q now >/dev/null
check "Q дописал хвост к своему файлу" same P Q $L
check "Q: тот же файл, а не замена целиком" test "$(stat -f %i "$T/Q/projects/$L")" = "$ino"
check "без изменений: ничего не передаётся" has Q 'отправлено файлов 0, получено 0' now

for i in 1 2 3; do say P -tmp-p4 long "ещё $i"; run P now >/dev/null; done
check "хвостов уровня 0 — четыре" test "$(segs P | grep -c -- '-0-')" = 4
run P now >/dev/null
check "не затихла — не сворачивается" test "$(nsegs P)" = 4
export SESSYNC_QUIET=0
run Q now >/dev/null
check "свёртку делает только Mac, дописавший последним" test "$(nsegs Q)" = 4
run P now >/dev/null
check "затихшая сессия свёрнута в один хвост уровня 1" sh -c "test \"\$(printf '%s\n' \"\$1\" | grep -c .)\" = 1 && printf '%s' \"\$1\" | grep -q -- '-1-'" _ "$(segs P)"
unset SESSYNC_QUIET
run Q now >/dev/null
check "после свёртки у Q тот же файл" same P Q $L
export SESSYNC_MAX_L0=3
for i in 1 2 3; do say P -tmp-p4 long "активно $i"; run P now >/dev/null; done
unset SESSYNC_MAX_L0
check "много хвостов в активной сессии — сворачиваются сразу" test "$(segs P | grep -c -- '-0-')" = 0 -a "$(nsegs P)" = 2
run R now >/dev/null
check "новый Mac собрал сессию из основы и хвостов" same P R $L
run Q now >/dev/null
check "и Q получил то же" same P Q $L
size0=$(at P "rclone lsf --format s ss:projects/$L")
# чужой хвост вне цепочки (остаток гонки двух Mac): на файл не влияет, под новой основой убирается
at P "printf x | rclone rcat ss:seg/projects/$L/0000000000000001-0000000000000002-0-000000000000-hostZ 2>/dev/null"
run Q now >/dev/null
check "хвост вне цепочки на файл не влияет" same P Q $L
for i in $(seq 1 220); do say P -tmp-p4 long "много нового $i $pad"; done
run P now >/dev/null
check "хвосты догнали основу — новая основа целиком" test "$(at P "rclone lsf --format s ss:projects/$L")" -gt "$size0"
check "под новой основой убраны все хвосты, и вне цепочки тоже" test "$(nsegs P)" = 0
run Q now >/dev/null; run R now >/dev/null
check "после новой основы у всех тот же файл" sh -c "cmp -s '$T/P/projects/$L' '$T/Q/projects/$L' && cmp -s '$T/P/projects/$L' '$T/R/projects/$L'"

echo "== Недописанная строка, конфликт, открытая сессия, потерянное состояние"
printf '{"type":"user","message":{"role":"user","content":"полстроки' >> "$T/P/projects/$L"
run P now >/dev/null
check "недописанная строка не отправляется" test "$(nsegs P)" = 0
printf ' и конец"},"timestamp":"2026-10-10T11:00:00Z"}\n' >> "$T/P/projects/$L"
run P now >/dev/null; run Q now >/dev/null
check "дописанная до конца — отправляется" same P Q $L
say Q -tmp-p4 long "коротко с Q"
say P -tmp-p4 long "с P длиннее, чем с Q, — эта версия останется основной"
run Q now >/dev/null; run P now >/dev/null; run Q now >/dev/null; run R now >/dev/null
check "конфликт: у всех под основным именем более длинная версия" sh -c "cmp -s '$T/P/projects/$L' '$T/Q/projects/$L' && cmp -s '$T/P/projects/$L' '$T/R/projects/$L'"
check "конфликт: в основной — строка P" contains "$T/Q/projects/$L" "с P длиннее"
check "конфликт: версия Q сохранена копией" contains "$T/Q/projects/$L.conflict1" "коротко с Q"
check "конфликт: копия есть и на P" contains "$T/P/projects/$L.conflict1" "коротко с Q"
check "конфликт: одна копия, не две" test ! -e "$T/Q/projects/$L.conflict2" -a ! -e "$T/P/projects/$L.conflict2"
run P now >/dev/null; run Q now >/dev/null; run P now >/dev/null
check "conflicts --delete на одном Mac" run P conflicts --delete
run P now >/dev/null; run Q now >/dev/null
check "копия конфликта удалена и на другом Mac" test ! -e "$T/Q/projects/$L.conflict1"
say P -tmp-p4 gone "сессия, которую удалят"
run P now >/dev/null; run Q now >/dev/null
mkdir -p "$T/Q/sessions"
printf '{"pid":%s,"sessionId":"gone"}\n' $$ > "$T/Q/sessions/$$.json"
rm "$T/P/projects/-tmp-p4/gone.jsonl"
run P now >/dev/null; run Q now >/dev/null
check "удалена на другом Mac, но открыта здесь — не удаляется" test -f "$T/Q/projects/-tmp-p4/gone.jsonl"
rm "$T/Q/sessions/$$.json"
run Q now >/dev/null
check "закрыли — удаляется" test ! -e "$T/Q/projects/-tmp-p4/gone.jsonl"
rm "$(stf Q engine/projects.json)"
check "состояние потеряно: без конфликтов и повторной отправки" has Q 'отправлено файлов 0, получено 0' now
check "состояние потеряно: копий конфликта нет" test -z "$(find "$T/Q/projects" -name '*.conflict*')"
run Q now >/dev/null
check "сверенное заново дальше сверяется по размеру и времени" python3 -I -c '
import json, sys
f = json.load(open(sys.argv[1]))["files"]
sys.exit(any(v.get("size") == -1 for v in f.values() if "s" in v))' "$(stf Q engine/projects.json)"

echo "== Вложения сессий: целиком"
A1=-tmp-p4/long/tool-results/t1.txt
mkdir -p "$T/P/projects/-tmp-p4/long/tool-results"
echo "вложение" > "$T/P/projects/$A1"
for i in 2 3 4 5; do echo "вложение $i" > "$T/P/projects/-tmp-p4/long/tool-results/t$i.txt"; done
run P now >/dev/null; run Q now >/dev/null
check "вложение пришло" same P Q $A1
echo "вложение, изменённое на P" > "$T/P/projects/$A1"
run P now >/dev/null; run Q now >/dev/null
check "изменённое вложение пришло" contains "$T/Q/projects/$A1" "изменённое на P"
A2=-tmp-p4/long/tool-results/t2.txt
echo "одинаково на обоих" > "$T/P/projects/$A2"; echo "одинаково на обоих" > "$T/Q/projects/$A2"
run P now >/dev/null; run Q now >/dev/null; run P now >/dev/null
check "одинаково изменённое на обоих Mac — не конфликт" test ! -e "$T/Q/projects/$A2.conflict1" -a ! -e "$T/P/projects/$A2.conflict1"
check "и дальше спокойно" has Q 'отправлено файлов 0, получено 0' now
# отправка оборвалась на части файлов (сбой сети): дошедший файл записан как отправленный, и его
# следующая правка здесь — не конфликт со своей же загрузкой (так появлялись копии на одном Mac)
A3=-tmp-p4/s9/subagents/agent-x.meta.json
mkdir -p "$(dirname "$T/P/projects/$A3")"; echo '{"agentType":"argus","finished":true}' > "$T/P/projects/$A3"
touch "$T/fail-copy"; SESSYNC_TEST_FAIL_COPY="$T/fail-copy" run P now >/dev/null
check "отправка оборвалась: дошедшее записано как отправленное" grep -q 'записаны как отправленные: 1' "$(stf P sync.log)"
echo '{"agentType":"argus"}' > "$T/P/projects/$A3"   # окно продолжило субагента: файл переписан, стал меньше
run P now >/dev/null; run Q now >/dev/null
check "сбой был" test ! -e "$T/fail-copy"
check "после оборванной отправки правка — не конфликт" test ! -e "$T/P/projects/$A3.conflict1"
check "и новая версия дошла до другого Mac" sh -c "! grep -q finished '$T/Q/projects/$A3'"
# целый файл переписан после плана, до отправки (окно дописало .meta.json субагента): прогон не падает,
# файл уходит в следующий раз
echo '{"agentType":"argus","finished":true,"description":"длинная версия"}' > "$T/P/projects/$A3"
printf '{"agentType":"argus","x":1}\n' > "$T/A3new"   # короче той, что видел план
SESSYNC_TEST_REWRITE="$T/A3new:$T/P/projects/$A3" run P now >/dev/null
check "переписанный во время прогона — прогон не упал" not grep -q 'стал короче' "$(stf P sync.log)"
check "в журнале — «отправлю в следующий раз»" grep -q 'изменился во время синхронизации' "$(stf P sync.log)"
run P now >/dev/null; run Q now >/dev/null
check "в следующий раз ушёл" grep -q '"x":1' "$T/Q/projects/$A3"
echo old > "$T/P/projects/-tmp-p4/old.sessync.tmp"; touch -t 202601010000 "$T/P/projects/-tmp-p4/old.sessync.tmp"
echo new > "$T/P/projects/-tmp-p4/new.sessync.tmp"
run P now >/dev/null; run Q now >/dev/null
check "старый временный файл прерванного запуска убран" test ! -e "$T/P/projects/-tmp-p4/old.sessync.tmp"
check "свежий не тронут (его может писать restore)" test -e "$T/P/projects/-tmp-p4/new.sessync.tmp"
check "временные файлы не синхронизируются" test ! -e "$T/Q/projects/-tmp-p4/new.sessync.tmp"
rm "$T/P/projects/-tmp-p4/new.sessync.tmp"
# переписанный целиком файл (.meta.json субагента): побеждает новая версия, даже если она меньше
echo "версия Q, старая, но больше версии P" > "$T/Q/projects/$A1"; touch -t 202601010000 "$T/Q/projects/$A1"
echo "версия P" > "$T/P/projects/$A1"
run Q now >/dev/null; run P now >/dev/null; run P now >/dev/null; run Q now >/dev/null
check "конфликт вложения: у обоих новая версия, хоть и меньше" sh -c "grep -q 'версия P' '$T/P/projects/$A1' && grep -q 'версия P' '$T/Q/projects/$A1'"
check "конфликт вложения: старая — копией у обоих" sh -c "grep -q 'версия Q' '$T/P/projects/$A1.conflict1' && grep -q 'версия Q' '$T/Q/projects/$A1.conflict1'"
check "в журнале — «здесь новее»" grep -q 'здесь новее' "$(stf P sync.log)"
rm "$T/P/projects/$A1.conflict1" "$T/Q/projects/$A1.conflict1"
run P now >/dev/null; run Q now >/dev/null
# время одно и то же — как раньше, большая версия
echo "версия Q, она больше версии P" > "$T/Q/projects/$A1"; touch -t 202601020000 "$T/Q/projects/$A1"
echo "версия P" > "$T/P/projects/$A1"; touch -t 202601020000 "$T/P/projects/$A1"
run Q now >/dev/null; run P now >/dev/null; run P now >/dev/null; run Q now >/dev/null
check "конфликт вложения, время одно: у обоих большая версия" sh -c "grep -q 'версия Q' '$T/P/projects/$A1' && grep -q 'версия Q' '$T/Q/projects/$A1'"
check "конфликт вложения, время одно: меньшая — копией у обоих" sh -c "grep -q 'версия P' '$T/P/projects/$A1.conflict1' && grep -q 'версия P' '$T/Q/projects/$A1.conflict1'"
rm "$T/P/projects/$A1" "$T/P/projects/$A1.conflict1"
run P now >/dev/null; run Q now >/dev/null
check "удалённое вложение удалено и на другом Mac" test ! -e "$T/Q/projects/$A1" -a ! -e "$T/Q/projects/$A1.conflict1"
check "и лежит в корзине" has P 't1.txt' trash
printf 'обрезано\n' > "$T/Q/projects/$L"   # транскрипт стал короче — порча, а не правка
run Q now >/dev/null; run P now >/dev/null
check "обрезанный транскрипт не затирает полный" test "$(lines "$T/P/projects/$L")" -gt 100
check "обрезанная версия сохранена копией" contains "$T/Q/projects/$L.conflict1" "обрезано"
check "на Q снова полная версия" same P Q $L
run Q conflicts --delete >/dev/null; run Q now >/dev/null; run P now >/dev/null

echo "== Сессия разошлась на двух Mac: другая ветка — отдельная сессия, открытая сессия не меняется"
mac K1; mac K2; mac K3
meta() {  # meta A project id — одни служебные строки Claude Code: сессию открыли и закрыли через /exit
  printf '{"type":"user","message":{"role":"user","content":"<command-name>/exit</command-name>"},"sessionId":"%s"}\n{"type":"last-prompt","lastPrompt":"x","sessionId":"%s"}\n' \
    "$3" "$3" >> "$T/$1/projects/$2/$3.jsonl"
}
others() { ls "$T/$1/projects/$2" | grep '\.jsonl$' | grep -vx "$3.jsonl"; }   # другие сессии проекта
waitrun() { local i; for i in $(seq 1 150); do pgrep -qf 'bin/sessync _run' || return 0; sleep 0.2; done; }
S1=11111111-1111-4111-8111-111111111111
k=$T/K1/projects/-tmp-k
say K1 -tmp-k $S1 "общее начало"
printf '{"type":"ai-title","aiTitle":"Ограничение запросов","sessionId":"%s"}\n' $S1 >> "$k/$S1.jsonl"
run K1 now >/dev/null; run K2 now >/dev/null
say K1 -tmp-k $S1 "ветка K1"
say K2 -tmp-k $S1 "ветка K2, она длиннее ветки K1"
run K1 now >/dev/null; run K2 now >/dev/null
F=$(others K2 -tmp-k $S1)
f=$T/K2/projects/-tmp-k/$F
check "под именем сессии — более длинная ветка" contains "$T/K2/projects/-tmp-k/$S1.jsonl" "ветка K2"
check "другая ветка — отдельная сессия, одна" test -n "$F" -a "$(printf '%s\n' "$F" | grep -c .)" = 1
check "в ней общее начало и ветка K1" sh -c "grep -q 'общее начало' '$f' && grep -q 'ветка K1' '$f'"
check "в ветке её собственный id" sh -c "! grep -q '\"sessionId\":\"$S1\"' '$f' && grep -q '\"sessionId\":\"${F%.jsonl}\"' '$f'"
check "заголовок ветки — «… (Branch)»" contains "$f" '"customTitle":"Ограничение запросов (Branch)"'
check "копий .conflict нет" test -z "$(find "$T/K2/projects/-tmp-k" -name '*.conflict*')"
say K1 -tmp-k $S1 "K1 продолжает свою ветку, не зная о развилке, и пишет много текста"
say K1 -tmp-k $S1 "и ещё одну длинную строку, так что его версия теперь длиннее версии K2"
run K1 now >/dev/null; run K1 now >/dev/null
check "K1: его ветка уже сессия — под именем остаётся версия K2" contains "$k/$S1.jsonl" "ветка K2"
check "K1: в основной нет строк K1 после развилки" not contains "$k/$S1.jsonl" "ветка K1"
check "K1: новые строки K1 дописаны в ветку" contains "$k/$F" "K1 продолжает"
check "K1: ветка по-прежнему одна" test "$(others K1 -tmp-k $S1)" = "$F"
run K2 now >/dev/null; run K3 now >/dev/null
check "у всех одна и та же сессия" sh -c "cmp -s '$k/$S1.jsonl' '$T/K2/projects/-tmp-k/$S1.jsonl' && cmp -s '$k/$S1.jsonl' '$T/K3/projects/-tmp-k/$S1.jsonl'"
check "и одна и та же ветка" sh -c "cmp -s '$k/$F' '$f' && cmp -s '$k/$F' '$T/K3/projects/-tmp-k/$F'"
check "дальше спокойно" has K1 'отправлено файлов 0, получено 0' now
check "conflicts называет ветку и команду" has K2 "claude -r ${F%.jsonl}" conflicts
check "status называет разошедшуюся сессию" has K2 'Последняя разошедшаяся сессия' status

S2=22222222-2222-4222-8222-222222222222
say K1 -tmp-k2 $S2 "начало второй"
run K1 now >/dev/null; run K2 now >/dev/null
say K2 -tmp-k2 $S2 "настоящее продолжение на K2"
meta K1 -tmp-k2 $S2
run K2 now >/dev/null; run K1 now >/dev/null; run K2 now >/dev/null
check "одни служебные строки — не повод для ветки" test -z "$(others K1 -tmp-k2 $S2)"
check "на K1 — переписка с K2" contains "$T/K1/projects/-tmp-k2/$S2.jsonl" "настоящее продолжение"
check "служебные строки K1 убраны" not contains "$T/K1/projects/-tmp-k2/$S2.jsonl" "command-name"
check "K1 и K2 одинаковы" same K1 K2 -tmp-k2/$S2.jsonl

S3=33333333-3333-4333-8333-333333333333
k3=$T/K1/projects/-tmp-k3/$S3.jsonl
say K1 -tmp-k3 $S3 "начало третьей"
run K1 now >/dev/null; run K2 now >/dev/null
mkdir -p "$T/K1/sessions"; printf '{"pid":%s,"sessionId":"%s"}\n' $$ $S3 > "$T/K1/sessions/$$.json"
say K2 -tmp-k3 $S3 "дописано на K2, пока на K1 сессия открыта"
run K2 now >/dev/null; run K1 now >/dev/null
check "открытая здесь сессия не меняется" not contains "$k3" "дописано на K2"
check "о ней сказано: ждёт закрытия" grep -q "^$S3	" "$(stf K1 held)"
rm "$T/K1/sessions/$$.json"; run K1 now >/dev/null
check "закрыли — дописанное пришло" contains "$k3" "дописано на K2"
printf '{"pid":%s,"sessionId":"%s"}\n' $$ $S3 > "$T/K1/sessions/$$.json"
say K1 -tmp-k3 $S3 "K1 пишет в открытой сессии"
say K2 -tmp-k3 $S3 "K2 пишет своё, и это гораздо длиннее того, что пишет K1"
run K2 now >/dev/null; run K1 now >/dev/null
check "открыта, а побеждает другая версия — файл не тронут" sh -c "grep -q 'K1 пишет' '$k3' && ! grep -q 'K2 пишет' '$k3'"
check "и ветки пока нет" test -z "$(others K1 -tmp-k3 $S3)"
rm "$T/K1/sessions/$$.json"; run K1 now >/dev/null
check "закрыли — под именем версия K2" sh -c "grep -q 'K2 пишет' '$k3' && ! grep -q 'K1 пишет' '$k3'"
check "а строки K1 — в отдельной сессии-ветке" sh -c "grep -l 'K1 пишет' '$T/K1/projects/-tmp-k3/'*.jsonl | grep -vq '$S3'"

S4=44444444-4444-4444-8444-444444444444
k4=$T/K1/projects/-tmp-k4/$S4.jsonl
say K1 -tmp-k4 $S4 "начало четвёртой"
run K1 now >/dev/null; run K2 now >/dev/null
say K2 -tmp-k4 $S4 "продолжение на K2"
run K2 now >/dev/null
hook() {  # hook A start|end json — хук Claude Code с его входом; ждёт фоновую синхронизацию
  printf '%s' "$3" | ss "$1" hook "$2" > "$T/hook.out" 2>&1; waitrun
}
resume() { hook "$1" start "{\"session_id\":\"$2\",\"source\":\"${4:-resume}\",\"transcript_path\":\"$T/$1/projects/$3/$2.jsonl\"}"; }
resume K1 $S4 -tmp-k4
check "claude -r старой версии: предупреждение" jq -e --arg s "$S4" '.systemMessage | contains("claude -r " + $s) and contains("hostK2")' "$T/hook.out"
check "и подсказка для Claude" jq -e '.hookSpecificOutput.additionalContext | contains("older")' "$T/hook.out"
check "файл открытой сессии не тронут" not contains "$k4" "продолжение на K2"
run K1 now >/dev/null
check "после выхода — свежая версия" contains "$k4" "продолжение на K2"
resume K1 $S4 -tmp-k4
check "свежая — без предупреждения" test ! -s "$T/hook.out"
resume K1 $S4 -tmp-k4 startup
check "новая сессия — хук молчит" test ! -s "$T/hook.out"
say K1 -tmp-k4 $S4 "дописано на K1 и ещё не отправлено"
resume K1 $S4 -tmp-k4
check "свои неотправленные строки — не повод для предупреждения" test ! -s "$T/hook.out"
run K1 now >/dev/null; run K2 now >/dev/null
pad=$(printf '%0900d' 0)
say K2 -tmp-k4 $S4 "длинная строка K2 уходит новой основой $pad"
printf '{"display":"вопрос с K2","timestamp":1790000000000,"project":"/tmp/-tmp-k4","sessionId":"%s"}\n' $S4 >> "$T/K2/history.jsonl"
run K2 now >/dev/null
check "строки ушли новой основой, без хвостов" test -z "$(at K2 "rclone lsf -R --files-only ss:seg/projects/-tmp-k4" 2>/dev/null)"
resume K1 $S4 -tmp-k4
check "имя другого Mac — из его истории промптов" jq -e '.systemMessage | contains("(hostK2)")' "$T/hook.out"
echo RESUME_CHECK=off >> "$T/K1/config/sessync/config"
resume K1 $S4 -tmp-k4
check "RESUME_CHECK=off: без проверки и ожидания" test ! -s "$T/hook.out"
sed -i '' '/RESUME_CHECK/d' "$T/K1/config/sessync/config"
run K1 now >/dev/null
say K2 -tmp-k4 $S4 "ещё с K2, пока на K1 сессия закрывается"
run K2 now >/dev/null
sleep 3 & spid=$!
printf '{"pid":%s,"sessionId":"%s"}\n' $spid $S4 > "$T/K1/sessions/$spid.json"
printf '{"session_id":"%s"}' $S4 | ss K1 hook end
for i in $(seq 1 75); do grep -q 'пока на K1 сессия закрывается' "$k4" && break; sleep 0.2; done
check "хук конца ждёт выхода claude и получает дописанное" contains "$k4" "пока на K1 сессия закрывается"
wait $spid 2>/dev/null; rm -f "$T/K1/sessions/$spid.json"; waitrun

S6=66666666-6666-4666-8666-666666666666
k6=$T/K1/projects/-tmp-k6/$S6.jsonl
say K1 -tmp-k6 $S6 "начало шестой"
run K1 now >/dev/null; run K2 now >/dev/null
sleep 60 & cpid=$!
SESSYNC_TEST_CLAUDE_PID=$cpid resume K1 $S6 -tmp-k6 startup
check "хук старта записал открытую сессию в свой список" test "$(cat "$(stf K1 open/$S6)" 2>/dev/null)" = "$cpid"
say K2 -tmp-k6 $S6 "с K2, пока сессия открыта на K1"
run K2 now >/dev/null; run K1 now >/dev/null
check "открыта по своему списку sessync (реестра Claude Code нет) — не меняется" not contains "$k6" "пока сессия открыта"
hook K1 end "{\"session_id\":\"$S6\",\"reason\":\"clear\"}"
check "/clear: сессия закрыта, хотя claude работает дальше" test ! -e "$(stf K1 open/$S6)"
check "и дописанное пришло" contains "$k6" "пока сессия открыта"
SESSYNC_TEST_CLAUDE_PID=$cpid resume K1 $S6 -tmp-k6 startup
kill $cpid; wait $cpid 2>/dev/null
say K2 -tmp-k6 $S6 "с K2 после выхода claude"
run K2 now >/dev/null; run K1 now >/dev/null
check "claude вышел — запись в списке не держит сессию" contains "$k6" "после выхода claude"
check "и убрана" test ! -e "$(stf K1 open/$S6)"

S7=77777777-7777-4777-8777-777777777777
k7=$T/K1/projects/-tmp-k7
line7() { printf '{"type": "user", "message": {"role": "user", "content": "%s"}, "sessionId": "%s"}\n' "$3" $S7 >> "$T/$1/projects/-tmp-k7/$S7.jsonl"; }
mkdir -p "$k7" "$T/K2/projects/-tmp-k7"; line7 K1 x "начало седьмой"
run K1 now >/dev/null; run K2 now >/dev/null
line7 K1 x "ветка K1"; line7 K2 x "ветка K2, длиннее"
run K1 now >/dev/null; run K2 now >/dev/null
check "строки не в ожидаемом формате — не ветка, а копия" sh -c "test -z \"\$(ls '$T/K2/projects/-tmp-k7' | grep -vx '$S7.jsonl' | grep -v conflict)\" && grep -q 'ветка K1' '$T/K2/projects/-tmp-k7/$S7.jsonl.conflict1'"
run K2 conflicts --delete >/dev/null; run K2 now >/dev/null; run K1 now >/dev/null

mkdir "$(stf K1 lock)"
(sleep 2; rmdir "$(stf K1 lock)") &
check "sessync в терминале ждёт идущую синхронизацию и синхронизирует" "${SESSYNC_PYTHON:-python3}" -I "$here/tests/tty.py" \
  --expect 'Жду, пока закончится' --expect 'Готово за' -- env CLAUDE_CONFIG_DIR="$T/K1" XDG_CONFIG_HOME="$T/K1/config" \
  XDG_STATE_HOME="$T/K1/state" XDG_CACHE_HOME="$T/K1/cache" SESSYNC_HOST=hostK1 "$here/bin/sessync" now
wait

echo "== Корзина и возврат сессии с хвостами"
say P -tmp-p4 segd "основа"
run P now >/dev/null
for i in $(seq 1 30); do say P -tmp-p4 segd "основа $i $pad"; done
run P now >/dev/null
say P -tmp-p4 segd "хвост 1"; run P now >/dev/null
say P -tmp-p4 segd "хвост 2"; run P now >/dev/null
check "у сессии есть хвосты" test "$(segs P | grep -c segd)" -ge 2
cp "$T/P/projects/-tmp-p4/segd.jsonl" "$T/segd.saved"
rm "$T/P/projects/-tmp-p4/segd.jsonl"
run P now >/dev/null
check "удалённая сессия с хвостами — в корзине" has P 'segd.jsonl' trash
check "хвосты удалённой сессии убраны из хранилища" test "$(segs P | grep -c segd)" = 0
check "restore собирает сессию из основы и хвостов" run P restore segd.jsonl
check "собрана байт в байт" cmp -s "$T/segd.saved" "$T/P/projects/-tmp-p4/segd.jsonl"
run P now >/dev/null; run Q now >/dev/null
check "возвращённая сессия ушла на другой Mac" cmp -s "$T/segd.saved" "$T/Q/projects/-tmp-p4/segd.jsonl"
check "status --remote показывает хвосты" has P 'хвосты' status --remote

echo "== История промптов: свой файл только дописывается"
for i in $(seq 1 40); do echo "{\"display\":\"промпт P $i $pad\",\"timestamp\":$i}" >> "$T/P/history.jsonl"; done
run P now >/dev/null; run Q now >/dev/null
check "Q получил историю P" contains "$T/Q/history.jsonl" "промпт P 40"
echo '{"display":"новый промпт P","timestamp":100}' >> "$T/P/history.jsonl"
run P now >/dev/null
check "ушёл только новый промпт" test "$(segs P history | grep hostP | cut -d';' -f1)" = "$(tail -n1 "$T/P/history.jsonl" | wc -c | tr -d ' ')"
run Q now >/dev/null
check "Q получил новый промпт" contains "$T/Q/history.jsonl" "новый промпт P"
echo '{"display":"промпт Q","timestamp":101}' >> "$T/Q/history.jsonl"
run Q now >/dev/null; run P now >/dev/null
check "P получил промпт Q" contains "$T/P/history.jsonl" "промпт Q"
check "свой промпт не задвоился" test "$(grep -c 'новый промпт P' "$T/P/history.jsonl")" = 1
mv "$(stf P engine/history.json)" "$T/history-state.saved"
mkdir -p "$T/P/state/sessync/history.old"; mv "$T"/P/state/sessync/history/* "$T/P/state/sessync/history.old/"
run P now >/dev/null
check "переустановка: свой файл истории продолжается, без конфликта" test -z "$(find "$T/P/state/sessync/history" -name '*.conflict*')"
check "переустановка: промпты не задвоились" test "$(grep -c 'новый промпт P' "$T/P/history.jsonl")" = 1

echo "== sessync forget: везде и с промптами, TRASH_DAYS — в корзине, restore возвращает; --now — насовсем"
mkdir -p "$T/s3/bucket9"
for m in FA FB; do mac $m; setconf $m bucket9; done
G1=aaaaaaaa-1111-4111-8111-111111111111   # забываем закрытую
G2=aaaaaaaa-2222-4222-8222-222222222222   # остаётся
G3=bbbbbbbb-3333-4333-8333-333333333333   # есть только в корзине
G4=cccccccc-4444-4444-8444-444444444444   # открыта на FA
G5=dddddddd-5555-4555-8555-555555555555   # текущая: ! sessync forget, потом хук конца
G6=eeeeeeee-6666-4666-8666-666666666666   # FB дописал её, ещё не зная
G7=ffffffff-7777-4777-8777-777777777777   # синхронизация выключена
G8=abababab-8888-4888-8888-888888888888   # передумали
G9=cdcdcdcd-9999-4999-8999-999999999999   # выключена и открыта: уходит после выхода
G11=fefefefe-1111-4111-8111-111111111111  # --now
G12=dcdcdcdc-1212-4212-8212-121212121212  # срок корзины истёк
f9=$T/FA/projects/-tmp-f
hl() {  # hl A session prompt [hash] — промпт в истории A (hash — вставленный текст в paste-cache)
  local pasted=""
  [ -n "${4:-}" ] && pasted="\"1\":{\"id\":1,\"type\":\"text\",\"contentHash\":\"$4\"}"
  printf '{"display":"%s","pastedContents":{%s},"timestamp":%s000,"project":"/tmp/f","sessionId":"%s"}\n' \
    "$3" "$pasted" "$(date +%s)" "$2" >> "$T/$1/history.jsonl"
}
inbucket() { at FA "rclone lsf -R --files-only ss:projects; rclone lsf -R --files-only ss:seg/projects" | grep -q "$1"; }
intrash() { at FA "rclone lsf -R --files-only ss:trash" | grep -q "$1"; }
opn() { mkdir -p "$T/$1/sessions"; printf '{"pid":%s,"sessionId":"%s"}\n' $$ "$2" > "$T/$1/sessions/$2.json"; }
cls() { rm -f "$T/$1/sessions/$2.json"; }
say FA -tmp-f $G1 "секретная разовая переписка"
say FA "-tmp-f/$G1/subagents" agent-1 "субагент секретной"
say FA -tmp-f $G2 "обычная переписка"
hl FA $G1 "секретный вопрос" 0123456789abcdef
hl FA $G2 "обычный вопрос"
mkdir -p "$T/FA/paste-cache" "$T/FA/session-env/$G1" "$T/FA/file-history/$G1" "$T/FA/security" "$T/claude-tmp/-tmp-f/$G1"
echo "вставленный секрет" > "$T/FA/paste-cache/0123456789abcdef.txt"
echo v1 > "$T/FA/file-history/$G1/v1"; echo '{}' > "$T/FA/security/security_warnings_state_$G1.json"
echo страница > "$T/claude-tmp/-tmp-f/$G1/page.html"
run FA now >/dev/null; run FB now >/dev/null
check "FB получил сессию и её промпт" sh -c "test -f '$T/FB/projects/-tmp-f/$G1.jsonl' && grep -q 'секретный вопрос' '$T/FB/history.jsonl'"
ss FA find секретная >/dev/null   # индекс поиска с её текстом
check "без id и не в сессии: спрашивает, какую" has FA 'Какую сессию' forget
check "не id: отказ" has FA 'не id сессии' forget 'zz;rm'
check "начало id у двух сессий: просит длиннее" has FA 'несколько сессий' forget aaaaaaaa -y
check "без терминала и без -y: просит подтвердить" has FA "sessync forget $G1 -y" forget $G1
check "и ничего не тронуто" test -f "$f9/$G1.jsonl" -a ! -e "$(stf FA forget/$G1)"
check "forget по началу id" has FA 'Готово: удалена здесь и в хранилище' forget aaaaaaaa-1111 -y
check "здесь: переписка и папка сессии удалены" test ! -e "$f9/$G1.jsonl" -a ! -e "$f9/$G1"
check "здесь: файлы Claude Code о ней удалены" sh -c "test ! -e '$T/FA/session-env/$G1' -a ! -e '$T/FA/file-history/$G1' -a ! -e '$T/FA/security/security_warnings_state_$G1.json' -a ! -e '$T/claude-tmp/-tmp-f/$G1'"
check "здесь: её промпт и вставленный текст удалены, остальное на месте" sh -c "! grep -q 'секретный вопрос' '$T/FA/history.jsonl' && grep -q 'обычный вопрос' '$T/FA/history.jsonl' && test ! -e '$T/FA/paste-cache/0123456789abcdef.txt'"
check "другая сессия на месте" test -f "$f9/$G2.jsonl"
check "поиск её не находит" has FA 'Ничего не найдено' find секретная
check "в индексе поиска её текста нет" absent "$T/FA/cache/sessync/find/text" "секретная"
check "в хранилище её нет" not inbucket $G1
check "она в корзине — её можно вернуть" intrash $G1
check "её промпт — тоже в корзине" sh -c "$(declare -f at); T='$T' here='$here'; at FA 'rclone lsf -R --files-only ss:trash' | grep -q 'history/$G1/hostFA.jsonl'"
check "sessync trash помечает забытую" has FA 'забыта (sessync forget)' trash
check "в хранилище — метка забытой сессии" sh -c "$(declare -f at); T='$T' here='$here'; at FA 'rclone lsf ss:forgotten' | grep -qx $G1"
check "история FA в хранилище — уже без её промпта" sh -c "$(declare -f at); T='$T' here='$here'; ! at FA 'rclone cat ss:history/hostFA.jsonl; rclone cat ss:seg/history/hostFA.jsonl' | grep -q 'секретный вопрос'"
check "запрос выполнен — метка на этом Mac снята" test ! -e "$(stf FA forget/$G1)"
check "рабочая папка движка после запуска убрана (в ней копии переписки)" test ! -e "$(stf FA engine/work-projects)"
check "дальше спокойно" has FA 'отправлено файлов 0, получено 0' now
run FB now >/dev/null
check "FB: сессия удалена" test ! -e "$T/FB/projects/-tmp-f/$G1.jsonl" -a ! -e "$T/FB/projects/-tmp-f/$G1"
check "FB: её промпта в истории нет, остальное есть" sh -c "! grep -q 'секретный вопрос' '$T/FB/history.jsonl' && grep -q 'обычный вопрос' '$T/FB/history.jsonl'"
check "FB: копия истории FA — версия хранилища, без конфликта" sh -c "! grep -q 'секретный вопрос' '$T/FB/state/sessync/history/hostFA.jsonl' && test -z \"\$(find '$T/FB/state/sessync/history' -name '*.conflict*')\""
check "FB: дальше спокойно" has FB 'отправлено файлов 0, получено 0' now
run FA now >/dev/null
check "FA: промпт не вернулся" not contains "$T/FA/history.jsonl" "секретный вопрос"
check "restore возвращает забытую с её промптами" has FA 'Её промпты вернулись в историю: 1' restore $G1
check "переписка и субагент на месте" sh -c "grep -q 'секретная разовая' '$f9/$G1.jsonl' && test -f '$f9/$G1/subagents/agent-1.jsonl'"
check "промпт в истории" contains "$T/FA/history.jsonl" "секретный вопрос"
check "метки в хранилище больше нет" not sh -c "$(declare -f at); T='$T' here='$here'; at FA 'rclone lsf ss:forgotten' | grep -qx $G1"
run FA now >/dev/null; run FB now >/dev/null
check "FB: вернулась и туда" contains "$T/FB/projects/-tmp-f/$G1.jsonl" "секретная разовая"
check "FB: и её промпт" contains "$T/FB/history.jsonl" "секретный вопрос"
check "забыть снова" has FA 'Готово' forget $G1 -y
run FB now >/dev/null
check "FB: снова удалена, и промпт тоже" sh -c "test ! -e '$T/FB/projects/-tmp-f/$G1.jsonl' && ! grep -q 'секретный вопрос' '$T/FB/history.jsonl'"
check "в контрольном файле — формат 3 (версии 2.x останавливаются)" sh -c "$(declare -f at); T='$T' here='$here'; at FA 'rclone cat ssk:keycheck' | grep -qx 'format 3'"

say FA -tmp-f $G3 "удалённая обычным способом"
run FA now >/dev/null; rm "$f9/$G3.jsonl"; run FA now >/dev/null
check "обычное удаление — в корзине" intrash $G3
check "--now сессии, которой здесь нет, — по полному id" has FA 'на этом Mac нет' forget $G3 --now -y
check "--now: её копии в корзине удалены" not intrash $G3

say FA -tmp-f $G11 "насовсем и сразу"
hl FA $G11 "вопрос насовсем"
run FA now >/dev/null
check "--now без id внутри сессии всё равно просит подтвердить" sh -c "$(declare -f ss); T='$T' here='$here'; export CLAUDE_CODE_SESSION_ID=$G11; ss FA forget --now | grep -q 'sessync forget $G11 --now -y'"
check "--now" has FA 'удалена насовсем' forget $G11 --now -y
check "--now: ни в хранилище, ни в корзине, промпта нигде нет" sh -c "$(declare -f at inbucket intrash); T='$T' here='$here'; ! inbucket $G11 && ! intrash $G11 && ! grep -q 'вопрос насовсем' '$T/FA/history.jsonl'"
check "--now: вернуть нечего" not run FA restore $G11

say FA -tmp-f $G12 "срок вышел"
run FA now >/dev/null
SESSYNC_TEST_TODAY=2020-01-01 ss FA forget $G12 -y >/dev/null
check "забытая «в прошлом» — в корзине" intrash $G12
run FA now >/dev/null   # новый день — очистка корзины
check "срок корзины вышел — удалена насовсем" not intrash $G12
check "и вернуть её нельзя" not run FA restore $G12

say FA -tmp-f $G4 "открытая сессия"
run FA now >/dev/null; run FB now >/dev/null
opn FA $G4
check "открытая: удалю, когда выйдете" has FA 'когда вы из неё выйдете' forget $G4 -y
say FA -tmp-f $G4 "дописано после forget"
run FA now >/dev/null; run FB now >/dev/null
check "пока открыта — файл не тронут" contains "$f9/$G4.jsonl" "дописано после forget"
check "и дописанное не отправляется" not contains "$T/FB/projects/-tmp-f/$G4.jsonl" "дописано после forget"
check "status: ждёт удаления" has FA 'Ждут удаления' status
cls FA $G4; run FA now >/dev/null
check "закрыли — удалена" test ! -e "$f9/$G4.jsonl"
run FB now >/dev/null
check "и на FB" test ! -e "$T/FB/projects/-tmp-f/$G4.jsonl"

say FA -tmp-f $G5 "текущая сессия"
hl FA $G5 "вопрос текущей сессии"
run FA now >/dev/null
opn FA $G5
check "без id внутри сессии — сама сессия, после выхода" sh -c "$(declare -f ss); T='$T' here='$here'; export CLAUDE_CODE_SESSION_ID=$G5; ss FA forget | grep -q 'когда вы из неё выйдете'"
cls FA $G5
hook FA end "{\"session_id\":\"$G5\"}"
check "хук конца: удалена здесь" test ! -e "$f9/$G5.jsonl"
check "и её промпт" not contains "$T/FA/history.jsonl" "вопрос текущей сессии"
check "и в хранилище её нет" not inbucket $G5
G10=edededed-1010-4010-8010-101010101010
say FA -tmp-f $G10 "текущая, а переменной с id нет"
sleep 60 & cpid=$!
SESSYNC_TEST_CLAUDE_PID=$cpid resume FA $G10 -tmp-f startup   # хук старта: сессия в списке открытых
check "без id и без CLAUDE_CODE_SESSION_ID — по процессу claude" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_TEST_CLAUDE_PID=$cpid ss FA forget | grep -q 'когда вы из неё выйдете'"
check "и это та самая сессия" test -e "$(stf FA forget/$G10)"
kill $cpid; wait $cpid 2>/dev/null
run FA now >/dev/null
check "claude вышел — удалена" test ! -e "$f9/$G10.jsonl"

# Фоновая сессия (claude --bg): хук идёт под `claude bg-spare`, тот — под `claude bg-pty-host` и общим
# `claude daemon`, который живёт дольше сессий. В список открытых — pid bg-spare, не демона
G11=edededed-1111-4011-8011-111111111111 G12=edededed-1212-4012-8012-121212121212
say FA -tmp-f $G11 "фоновая сессия"
sleep 60 & dpid=$!; sleep 60 & hpid=$!; sleep 60 & spid=$!; sleep 60 & ipid=$!
procs="$T/procs.tsv"
printf '%s\t%s\t%s\t%s\n' \
  $spid $hpid "claude bg-spare" "claude bg-spare --bg-spare /tmp/x.claim.sock" \
  $hpid $dpid "claude bg-pty-host" "claude bg-pty-host --bg-pty-host /tmp/x.pty.sock 200 50" \
  $dpid 1 "/Users/u/.local/bin/claude" "/Users/u/.local/bin/claude daemon run --origin transient" \
  $ipid 1 "/Users/u/.local/bin/claude" "/Users/u/.local/bin/claude --agent hq" > "$procs"
echo $dpid > "$(stf FA open)/$G12"   # запись версии 3.0.1: фоновая сессия под pid демона
SESSYNC_TEST_PROCS=$procs SESSYNC_TEST_PPID=$spid resume FA $G11 -tmp-f startup
check "фоновая сессия: в списке открытых pid bg-spare" test "$(cat "$(stf FA open)/$G11")" = $spid
check "старая запись с pid демона убрана" test ! -e "$(stf FA open)/$G12"
SESSYNC_TEST_PROCS=$procs SESSYNC_TEST_PPID=$hpid resume FA $G12 -tmp-f startup
check "хук прямо под службой фоновых сессий — без записи" test ! -e "$(stf FA open)/$G12"
SESSYNC_TEST_PROCS=$procs SESSYNC_TEST_PPID=$ipid resume FA $G12 -tmp-f startup
check "обычный claude — его pid" test "$(cat "$(stf FA open)/$G12")" = $ipid
kill $spid; wait $spid 2>/dev/null
check "сессия остановлена, демон жив — forget удаляет сразу" has FA 'Готово' forget $G11 -y
check "и файла нет" test ! -e "$f9/$G11.jsonl"
kill $dpid $hpid $ipid; wait $dpid $hpid $ipid 2>/dev/null

say FA -tmp-f $G6 "начало G6"
run FA now >/dev/null; run FB now >/dev/null
say FB -tmp-f $G6 "FB дописал, ещё не зная"
hl FB $G6 "вопрос FB в G6"
check "forget на FA" has FA 'Готово' forget $G6 -y
run FB now >/dev/null
check "FB: дописанное не вернуло её в хранилище" not inbucket $G6
check "FB: удалена и там" test ! -e "$T/FB/projects/-tmp-f/$G6.jsonl"
check "FB: свой промпт этой сессии тоже удалён и не отправлен" not contains "$T/FB/history.jsonl" "вопрос FB в G6"
run FA now >/dev/null
check "FA: промпт FB не пришёл" not contains "$T/FA/history.jsonl" "вопрос FB в G6"

say FA -tmp-f $G7 "сессия при выключенной синхронизации"
say FA -tmp-f $G9 "выключено и открыта"
run FA now >/dev/null
run FA off >/dev/null
check "выключено: удалена на этом Mac" has FA 'Синхронизация выключена' forget $G7 -y
check "файла нет" test ! -e "$f9/$G7.jsonl"
check "в хранилище пока есть" inbucket $G7
check "отменить, когда файлы уже удалены, — нельзя" has FA 'Отменить уже нельзя' forget --cancel $G7
opn FA $G9   # отправлена до выключения целиком
check "выключено и открыта: после выхода" has FA 'когда вы из неё выйдете' forget $G9 -y
cls FA $G9
printf '{"session_id":"%s"}' $G9 | ss FA hook end
for i in $(seq 1 75); do test -e "$f9/$G9.jsonl" || break; sleep 0.2; done
check "выключено: хук конца удалил её на этом Mac" test ! -e "$f9/$G9.jsonl"
run FA on >/dev/null
check "включили — из хранилища удалена" not inbucket $G7
check "и лежит в корзине" intrash $G7

say FA -tmp-f $G8 "передумали"
opn FA $G8
ss FA forget $G8 -y >/dev/null
check "отмена" has FA 'Отменено' forget --cancel $G8
cls FA $G8
run FA now >/dev/null; run FB now >/dev/null
check "отменённая осталась и синхронизируется" test -f "$T/FB/projects/-tmp-f/$G8.jsonl"
check "отменять нечего" has FA 'Отменять нечего' forget --cancel $G8
check "английский: forget" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_LANG=en ss FA forget --cancel $G8 | grep -q 'Nothing to undo'"

echo "== Другое имя пользователя на другом Mac"
mkdir -p "$T/s3/bucket7"
for m in U V; do mac $m; setconf $m bucket7; done
hu() { HOME=/Users/alice ss U "$@"; }   # первый Mac: /Users/alice
hv() { HOME=/home/bob ss V "$@"; }      # второй: другое имя и другая система путей
mkdir -p "$T/U/projects/-Users-alice-work-app"
printf '{"type":"user","message":{"role":"user","content":"путь alice"},"cwd":"/Users/alice/work/app","timestamp":"2026-10-10T10:00:00Z","sessionId":"u1"}\n' \
  > "$T/U/projects/-Users-alice-work-app/u1.jsonl"
echo '{"display":"промпт alice","timestamp":1,"project":"/Users/alice/work/app"}' > "$T/U/history.jsonl"
check "U: синхронизация" hu now
check "V: синхронизация" hv now
check "V: папка проекта названа по своей домашней папке" test -f "$T/V/projects/-home-bob-work-app/u1.jsonl"
check "V: под чужим именем папки нет" test ! -e "$T/V/projects/-Users-alice-work-app"
check "V: в истории промптов — свой путь проекта" contains "$T/V/history.jsonl" '"project":"/home/bob/work/app"'
printf '{"type":"user","message":{"role":"user","content":"ответ bob"},"cwd":"/home/bob/work/app","timestamp":"2026-10-10T11:00:00Z","sessionId":"u1"}\n' \
  >> "$T/V/projects/-home-bob-work-app/u1.jsonl"
mkdir -p "$T/V/projects/-home-bob-other"; say V -home-bob-other v1 "проект bob"
echo '{"display":"промпт bob","timestamp":2,"project":"/home/bob/other"}' >> "$T/V/history.jsonl"
check "V: отправка" hv now
check "U: получение" hu now
check "U: дописанное пришло в ту же сессию" contains "$T/U/projects/-Users-alice-work-app/u1.jsonl" "ответ bob"
check "U: новый проект V — под домашней папкой U" test -f "$T/U/projects/-Users-alice-other/v1.jsonl"
check "U: промпт V — с путём U" contains "$T/U/history.jsonl" '"project":"/Users/alice/other"'
check "в хранилище — имена по домашней папке хранилища" sh -c "$(declare -f at); T='$T' here='$here'; at U 'rclone lsf ss:projects' | grep -q '^-Users-alice-other/'"
check "поиск на V: путь проекта — свой" sh -c "$(declare -f ss); T='$T' here='$here'; HOME=/home/bob ss V find путь | grep -q '~/work/app'"
check "status на V называет пересчёт папок" sh -c "$(declare -f ss); T='$T' here='$here'; HOME=/home/bob ss V status | grep -q '/Users/alice в хранилище = /home/bob'"

echo "== Один проект в разных папках: ~/work и ~/Projects под одним именем"
mkdir -p "$T/s3/names"   # свои хранилища: bucket8 и bucket9 заняты другими разделами
pairs() { local m=$1; shift; setconf "$m" "${PB:-names}"; printf '%s\n' "$@" >> "$T/$m/config/sessync/config"; }
ma() { HOME=/Users/alice ss MA "$@"; }     # ~/work
mb() { HOME=/home/bob ss MB "$@"; }        # ~/Projects, другая домашняя папка
tell() {  # tell Mac id папка текст — реплика в сессии, папка названа, как её называет Claude Code
  local f="$T/$1/projects/$(printf %s "$3" | sed 's/[^A-Za-z0-9]/-/g')/$2.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '{"type":"user","message":{"role":"user","content":"%s"},"cwd":"%s","timestamp":"2026-10-10T10:00:00Z","sessionId":"%s"}\n' \
    "$4" "$3" "$2" >> "$f"
}
keys() { at "$1" "rclone lsf -R --files-only ss:projects" | sort; }   # что лежит в хранилище
tree() { (cd "$T/$1/projects" && find . -type f | sort | while read -r f; do cksum "$f"; done); }
none() { [ -z "$(find "$T/$1/projects" -path "$2" 2>/dev/null)" ]; }
for m in MA MB; do mac $m; done
pairs MA '~/work = WORK' '~/work/site=SITE'
pairs MB '~/Projects = WORK' '~/www = SITE'
tell MA p1 /Users/alice/work/app "из work"
tell MA p2 /Users/alice/work/site/blog "из site"
tell MA p3 /Users/alice/work-old "сосед work"
tell MA p4 /Users/alice/other "без имени"
echo '{"display":"промпт A","timestamp":1,"project":"/Users/alice/work/app"}' > "$T/MA/history.jsonl"
check "MA: синхронизация" ma now
check "MB: синхронизация" mb now
check "формат хранилища — 5" sh -c "$(declare -f at); T='$T' here='$here'; at MA 'rclone cat ssk:keycheck' | grep -qx 'format 5'"
check "MB: сессия из ~/work — в ~/Projects" test -f "$T/MB/projects/-home-bob-Projects-app/p1.jsonl"
check "MB: длиннейшая папка выигрывает: ~/work/site → ~/www" test -f "$T/MB/projects/-home-bob-www-blog/p2.jsonl"
check "MB: ~/work-old — не внутри ~/work" test -f "$T/MB/projects/-home-bob-work-old/p3.jsonl"
check "MB: папка без имени — по домашней папке" test -f "$T/MB/projects/-home-bob-other/p4.jsonl"
check "MB: содержимое сессии не меняется" contains "$T/MB/projects/-home-bob-Projects-app/p1.jsonl" '"cwd":"/Users/alice/work/app"'
check "MB: история промптов — свой путь" contains "$T/MB/history.jsonl" '"project":"/home/bob/Projects/app"'
check "MB: поиск называет папку этого Mac" sh -c "$(declare -f ss); T='$T' here='$here'; HOME=/home/bob ss MB find 'из work' | grep -q '~/Projects/app'"
check "MB: status называет имена папок" sh -c "$(declare -f ss); T='$T' here='$here'; HOME=/home/bob ss MB status | grep -q 'Projects = WORK'"
check "в хранилище — имена, а не пути" sh -c "$(declare -f at keys); T='$T' here='$here'; keys MA | grep -q '^@WORK-app/' && keys MA | grep -q '^@SITE-blog/' && ! keys MA | grep -q 'work-app\|Projects'"
tell MB p1 /home/bob/Projects/app "ответ B"
tell MB p5 /home/bob/Projects/new "новый у B"
echo '{"display":"промпт B","timestamp":2,"project":"/home/bob/Projects/new"}' >> "$T/MB/history.jsonl"
check "MB: отправка" mb now
check "MA: получение" ma now
check "MA: продолжение пришло в ту же сессию" contains "$T/MA/projects/-Users-alice-work-app/p1.jsonl" "ответ B"
check "MA: новый проект — в ~/work" test -f "$T/MA/projects/-Users-alice-work-new/p5.jsonl"
check "MA: промпт B — свой путь" contains "$T/MA/history.jsonl" '"project":"/Users/alice/work/new"'
check "MA: промпт A один и прежний" test "$(grep -c 'промпт A' "$T/MA/history.jsonl")" = 1
check "MA: чужих папок нет" sh -c "$(declare -f none); T='$T'; none MA '*Projects*' && none MA '*@*' && none MA '*bob*'"
a1=$(tree MA) b1=$(tree MB) s1=$(keys MA)
ma now >/dev/null; mb now >/dev/null; ma now >/dev/null
check "повторный запуск ничего не меняет" test "$a1$b1$s1" = "$(tree MA)$(tree MB)$(keys MA)"

echo "== Имена папок: переезд того, что уже лежит в хранилище"
mkdir -p "$T/s3/moved"; PB=moved
na() { HOME=/Users/alice ss NA "$@"; }
nb() { HOME=/home/bob ss NB "$@"; }
for m in NA NB; do mac $m; setconf $m moved; done
tell NA q1 /Users/alice/work/app "старая A"
tell NA q2 /Users/alice/work "сама папка"
tell NB q3 /home/bob/Projects/app "старая B"
echo '{"display":"промпт A","timestamp":1,"project":"/Users/alice/work/app"}' > "$T/NA/history.jsonl"
echo '{"display":"промпт B","timestamp":2,"project":"/home/bob/Projects/app"}' > "$T/NB/history.jsonl"
na now >/dev/null; nb now >/dev/null; na now >/dev/null
tell NA q1 /Users/alice/work/app "хвост A"; na now >/dev/null   # в хранилище — основа и хвост
check "без пар формат прежний" sh -c "$(declare -f at); T='$T' here='$here'; at NA 'rclone cat ssk:keycheck' | grep -qx 'format 3'"
check "без пар путь — в имени папки, как раньше" sh -c "$(declare -f at keys); T='$T' here='$here'; keys NA | grep -q '^-Users-alice-work-app/q1' && ! keys NA | grep -q '^@'"
check "без пар нет ни карты, ни папки имён в хранилище" sh -c "$(declare -f at); T='$T' here='$here'; [ ! -e '$T/NA/state/sessync/map.json' ] && ! at NA 'rclone lsf ss:' | grep -q folders"
cp -R "$T/s3/moved" "$T/s3/movedi"; for m in NA NB; do cp -R "$T/$m" "$T/${m}0"; done   # для обрыва
pairs NA '~/work = WORK'; pairs NB '~/Projects = WORK'
check "NA: синхронизация с парой" na now
check "NA: папки в хранилище переехали" sh -c "$(declare -f at keys); T='$T' here='$here'; keys NA | grep -q '^@WORK-app/q1' && keys NA | grep -q '^@WORK/q2' && ! keys NA | grep -q '^-Users-alice-work'"
check "NA: свои папки на месте" test -f "$T/NA/projects/-Users-alice-work-app/q1.jsonl"
check "NB: синхронизация с парой" nb now
check "NA: ещё раз" na now
check "NB: ещё раз" nb now
check "NB: старая сессия A — в ~/Projects, с хвостом" contains "$T/NB/projects/-home-bob-Projects-app/q1.jsonl" "хвост A"
check "NA: старая сессия B — в ~/work" test -f "$T/NA/projects/-Users-alice-work-app/q3.jsonl"
check "NB: папка с самим именем" test -f "$T/NB/projects/-home-bob-Projects/q2.jsonl"
stored() { at "$1" "rclone lsf -R --files-only --format pst ss:projects; rclone lsf -R --files-only --format pst ss:seg" | sort; }
one() { [ "$(find "$T/$1/projects" -name '*.jsonl' | wc -l | tr -d ' ')" = 3 ]; }
check "NA: три сессии, дублей нет" one NA
check "NB: три сессии, дублей нет" one NB
check "в хранилище — по одному файлу на сессию" sh -c "$(declare -f at keys); T='$T' here='$here'; [ \$(keys NA | grep -c jsonl) = 3 ] && ! keys NA | grep -v '^@WORK'"
check "NB: промпты — свои пути, без повторов" sh -c "[ \$(wc -l < '$T/NB/history.jsonl') = 2 ] && [ \$(grep -c /home/bob/Projects/app '$T/NB/history.jsonl') = 2 ]"
check "расхождений нет" test ! -s "$(stf NA forks)" -a ! -s "$(stf NB forks)"
a1=$(tree NA) b1=$(tree NB) s1=$(keys NA) o1=$(stored NA)
na now >/dev/null; nb now >/dev/null
check "повторный запуск ничего не меняет" test "$a1$b1$s1$o1" = "$(tree NA)$(tree NB)$(keys NA)$(stored NA)"
check "NA: журнал после повтора без ошибок" absent "$(stf NA log.txt)" "Traceback"
tell NB q1 /home/bob/Projects/app "продолжение B"; nb now >/dev/null; na now >/dev/null
check "NA: продолжение B дошло после переезда" contains "$T/NA/projects/-Users-alice-work-app/q1.jsonl" "продолжение B"

echo "== Имена папок: переезд, оборванный на полпути"
# rclone, который после N-й записи в хранилище убивает того, кто его позвал
mkdir -p "$T/killer"; real=$(command -v rclone)
cat > "$T/killer/rclone" <<EOF
#!/bin/bash
"$real" "\$@"; rc=\$?
case "\$1" in copy|copyto|move|moveto|delete|deletefile|rcat|purge) ;; *) exit \$rc ;; esac
n=\$(cat "$T/kill" 2>/dev/null); [ -n "\$n" ] || exit \$rc
n=\$((n - 1)); if [ \$n -gt 0 ]; then echo \$n > "$T/kill"; exit \$rc; fi
rm -f "$T/kill"; kill -9 \$PPID; exit 1
EOF
chmod +x "$T/killer/rclone"
mkdir -p "$T/killer/src/bin"; ln -s "$here/lib" "$T/killer/src/lib"   # sessync сам ставит Homebrew первым в PATH
sed "s|^export PATH=\"|&$T/killer:|" "$here/bin/sessync" > "$T/killer/src/bin/sessync"; chmod +x "$T/killer/src/bin/sessync"
for step in $(seq 1 ${STEPS:-40}); do
  PB=movedi$step; mkdir -p "$T/s3/$PB"; cp -R "$T/s3/movedi/." "$T/s3/$PB/"
  for m in NA NB; do rm -rf "$T/$m"; cp -R "$T/${m}0" "$T/$m"; done
  pairs NA '~/work = WORK'; pairs NB '~/Projects = WORK'
  echo "$step" > "$T/kill"; (here="$T/killer/src"; na now) >/dev/null 2>&1; rc=$?
  left=$(cat "$T/kill" 2>/dev/null)
  rm -f "$T/kill"; na now >/dev/null; nb now >/dev/null; na now >/dev/null; nb now >/dev/null
  ok=1; one NA && one NB || ok=0
  for t in "старая A" "хвост A" "старая B" "сама папка"; do
    for m in NA NB; do [ "$(grep -rhF "$t" "$T/$m/projects" | wc -l | tr -d ' ')" = 1 ] || ok=0; done
  done
  [ "$(keys NA | grep -c jsonl)" = 3 ] && ! keys NA | grep -qv '^@WORK' || ok=0
  [ ! -s "$(stf NA forks)" ] && [ ! -s "$(stf NB forks)" ] || ok=0
  check "обрыв после записи в хранилище №$step (код $rc): всё цело, без дублей" test $ok = 1
  [ -z "$left" ] || break   # до конца дошло без обрыва
done
check "обрывы проверены до самого конца переезда" test -n "$left"

echo "== Имена папок: две разошедшиеся версии одной сессии сходятся под одним именем"
txt() { grep -rhoF --include='*.jsonl' -- "$2" "$T/$1/projects" 2>/dev/null | wc -l | tr -d ' '; }
da() { HOME=/Users/alice ss "$@" now; }
db() { HOME=/home/bob ss "$@" now; }
U=71111111-1111-4111-8111-111111111111
# движок, который обрывается сразу после переезда папок на этом Mac: состояние ещё прежнее
mkdir -p "$T/cut/bin"; cp "$here/bin/sessync" "$T/cut/bin/"; cp -R "$here/lib" "$T/cut/lib"
sed 's/^\( *\)moved = self.move_here(opened)$/&; os._exit(9)/' "$here/lib/engine.py" > "$T/cut/lib/engine.py"
check "движок с обрывом собран" grep -q 'os._exit(9)' "$T/cut/lib/engine.py"
part() {  # part W L короче|равна|длиннее сразу|обрыв|новая — W: старая папка, её имя уже у A; L: пара у B
  local W=$1 L=$2 size=$3 how=$4 pad="подлиннее подлиннее подлиннее" w="ВеткаW" l="ВеткаL" b a c n ok=1 m
  [ "$size" = короче ] && w="$w $pad"; [ "$size" = длиннее ] && l="$l $pad"
  k=$((k + 1)); b=part$k a=PA$k c=PB$k n=PN$k; mkdir -p "$T/s3/$b"; PB=$b
  for m in $a $c $n; do mac $m; setconf $m $b; done
  tell $c $U "/home/bob/$W/app" "общее"
  mkdir -p "$T/$c/projects/-home-bob-$L-app"; cp "$T/$c/projects/-home-bob-$W-app/$U.jsonl" "$T/$c/projects/-home-bob-$L-app/"
  tell $c $U "/home/bob/$W/app" "$w"
  [ "$how" = новая ] && mv "$T/$c/projects/-home-bob-$L-app" "$T/later$k"
  [ "$how" = новая ] || tell $c $U "/home/bob/$L/app" "$l"
  db $c >/dev/null; da $a >/dev/null
  pairs $a "~/$W = WORK"; da $a >/dev/null
  [ "$how" = новая ] && { mv "$T/later$k" "$T/$c/projects/-home-bob-$L-app"; tell $c $U "/home/bob/$L/app" "$l"; }
  pairs $c "~/$L = WORK"
  [ "$how" = обрыв ] && (here="$T/cut"; db $c) >/dev/null 2>&1
  db $c >/dev/null
  # сразу, пока A не вернул свою версию: в хранилище уже обе
  HOME=/Users/new ss $n now >/dev/null
  for m in $c $n; do [ "$(txt $m ВеткаW)" -ge 1 ] && [ "$(txt $m ВеткаL)" -ge 1 ] || ok=0; done
  da $a >/dev/null; db $c >/dev/null; da $a >/dev/null
  HOME=/Users/new ss $n now >/dev/null
  for m in $a $c $n; do [ "$(txt $m ВеткаW)" = 1 ] && [ "$(txt $m ВеткаL)" = 1 ] || ok=0; done
  check "$W → $L, вторая $size, $how: обе ветки на обоих Mac и в хранилище" test $ok = 1
}
k=0
for how in сразу обрыв; do for size in короче равна длиннее; do part aaa zzz $size $how; part zzz aaa $size $how; done; done
part aaa zzz длиннее новая; part zzz aaa длиннее новая; part aaa zzz равна новая

echo "== Имена папок: вложения одного размера с разным содержимым"
mkdir -p "$T/s3/attach"; PB=attach
for m in VA VB; do mac $m; setconf $m attach; done
att() { mkdir -p "$T/$1/projects/$2/$U/tool-results"; printf %s "$4" > "$T/$1/projects/$2/$U/tool-results/$3"; }
tell VA $U /Users/alice/work/app "общее"; tell VB $U /home/bob/Projects/app "общее"
att VA -Users-alice-work-app x.txt "вложение A"; att VB -home-bob-Projects-app x.txt "вложение B"
att VA -Users-alice-work-app y.txt "одинаковое"; att VB -home-bob-Projects-app y.txt "одинаковое"
db VB >/dev/null; pairs VA '~/work = WORK'; da VA >/dev/null
pairs VB '~/Projects = WORK'; db VB >/dev/null; da VA >/dev/null; db VB >/dev/null; da VA >/dev/null
for m in VA VB; do for t in A B; do
  check "$m: вложение $t цело" grep -rqF "вложение $t" "$T/$m/projects"
done; done
check "вложение с тем же содержимым — одно" test "$(keys VA | grep -c '/y\.txt')" = 1
check "под прежними именами ничего не осталось" sh -c "$(declare -f at keys); T='$T' here='$here'; ! keys VA | grep -v '^@WORK'"
# объединил третий Mac: у VE под новым именем уже другое вложение того же размера, что было его
mkdir -p "$T/s3/attach3"; PB=attach3
for m in VD VE VF; do mac $m; setconf $m attach3; done
tell VD $U /Users/alice/work/app "общее"; tell VE $U /home/bob/Projects/app "общее"
att VD -Users-alice-work-app x.txt "вложение A"; att VE -home-bob-Projects-app x.txt "вложение B"
db VE >/dev/null; pairs VD '~/work = WORK'; da VD >/dev/null
pairs VF '~/Projects = WORK'; db VF >/dev/null; db VF >/dev/null
check "третий Mac: переезд за VE сделан" sh -c "$(declare -f at keys); T='$T' here='$here'; ! keys VF | grep -v '^@WORK'"
db VE >/dev/null; db VE >/dev/null
for t in A B; do check "третий Mac: VE: вложение $t цело" grep -rqF "вложение $t" "$T/VE/projects"; done

echo "== Имена папок: Mac без пары, ошибка в config, обе стороны с одной сессией, корзина, длинные пути"
mkdir -p "$T/s3/bucket10"; PB=bucket10
oa() { HOME=/Users/alice ss OA "$@"; }
ob() { HOME=/home/bob ss OB "$@"; }
oc() { HOME=/Users/carl ss OC "$@"; }
for m in OA OB OC; do mac $m; setconf $m bucket10; done
F1=61111111-1111-4111-8111-111111111111 F2=62222222-2222-4222-8222-222222222222 F3=63333333-3333-4333-8333-333333333333
files() { find "$T/s3/bucket10" -type f | wc -l | tr -d ' '; }
for bad in '~/work = МОЁ' '~/work =' '~/work'; do
  pairs OA "$bad"
  check "config «${bad}»: отказ" sh -c "$(declare -f ss oa); T='$T' here='$here'; ! oa now"
  check "config «${bad}»: причина и строка названы" contains "$(stf OA error)" "$bad"
done
pairs OA '~/work = WORK' '~/code = WORK'
check "две папки с одним именем: отказ" sh -c "$(declare -f ss oa); T='$T' here='$here'; ! oa now"
check "две папки с одним именем: причина" contains "$(stf OA error)" "две папки с именем WORK"
check "с ошибкой в config ничего не отправлено" test "$(files)" = 0
# обе машины уже знают одну сессию: F1 одинаковая, F2 продолжена на обеих по-разному
setconf OA bucket10
tell OA $F1 /Users/alice/work/app "общая"; tell OA $F2 /Users/alice/work/app "начало"; tell OA $F3 /Users/alice/work/app "забыть"
oa now >/dev/null
mkdir -p "$T/OB/projects/-home-bob-Projects-app"; cp -p "$T/OA/projects/-Users-alice-work-app/"*.jsonl "$T/OB/projects/-home-bob-Projects-app/"
ob now >/dev/null
tell OA $F2 /Users/alice/work/app "по пути A"; tell OB $F2 /home/bob/Projects/app "по пути B"
oa now >/dev/null; ob now >/dev/null
echo '{"display":"промпт забыть","timestamp":5,"project":"/Users/alice/work/app","sessionId":"'$F3'"}' >> "$T/OA/history.jsonl"
pairs OA '~/work = WORK'; pairs OB '~/Projects = WORK'
oa now >/dev/null; ob now >/dev/null; oa now >/dev/null; ob now >/dev/null; oa now >/dev/null
for m in OA OB; do
  check "$m: общая сессия одна" test "$(find "$T/$m/projects" -name "$F1.jsonl" | wc -l | tr -d ' ')" = 1
  check "$m: оба продолжения целы" sh -c "grep -rqF 'по пути A' '$T/$m/projects' && grep -rqF 'по пути B' '$T/$m/projects'"
  check "$m: разошедшаяся — одной веткой" test "$(grep -rlF начало "$T/$m/projects" --include='*.jsonl' | wc -l | tr -d ' ')" = 2
done
check "OC без пары: синхронизация" oc now
check "OC без пары: папка первого Mac" test -f "$T/OC/projects/-Users-carl-work-app/$F1.jsonl"
tell OC c1 /Users/carl/work/new "с третьего Mac"; oc now >/dev/null; ob now >/dev/null
check "OB: сессия Mac без пары — в ~/Projects" test -f "$T/OB/projects/-home-bob-Projects-new/c1.jsonl"
echo "-- корзина"
check "OB: forget" ob forget $F3 -y
oa now >/dev/null; oc now >/dev/null
check "OA: забытая удалена" test ! -e "$T/OA/projects/-Users-alice-work-app/$F3.jsonl"
check "OA: промпт забытой удалён" absent "$T/OA/history.jsonl" "промпт забыть"
check "OA: в корзине видна" has OA "$F3" trash
check "OA: restore" oa restore $F3
oa now >/dev/null; ob now >/dev/null
check "OA: вернулась в ~/work" test -f "$T/OA/projects/-Users-alice-work-app/$F3.jsonl"
check "OB: вернулась в ~/Projects" test -f "$T/OB/projects/-home-bob-Projects-app/$F3.jsonl"
check "OB: промпт вернулся со своим путём" sh -c "grep 'промпт забыть' '$T/OB/history.jsonl' | grep -q /home/bob/Projects/app"
echo "-- длинные пути"
long=$(printf 'очень-длинная-папка/%.0s' 1 2 3 4 5 6 7 8 9 10 11 12)end
cut200() { printf '%s' "$1" | "$PY3" -I -c 'import re,sys; print(re.sub(r"[^A-Za-z0-9]", "-", sys.stdin.buffer.read().decode())[:200])'; }
PY3=${SESSYNC_PYTHON:-python3}
longs() {  # longs Mac путь хеш id текст — сессия в папке, имя которой Claude Code сократил
  local d; d="$T/$1/projects/$(cut200 "$2")-$3"; mkdir -p "$d"
  printf '{"type":"user","message":{"role":"user","content":"%s"},"cwd":"%s","sessionId":"%s","timestamp":"2026-10-10T10:00:00Z"}\n' "$5" "$2" "$4" >> "$d/$4.jsonl"
}
longs OA "/Users/alice/work/$long" abc123 g1 "длинная A"
longs OB "/home/bob/Projects/$long" zzz999 g2 "длинная B"   # хеш на другом Mac другой
oa now >/dev/null; ob now >/dev/null; oa now >/dev/null; ob now >/dev/null
check "длинный путь: OB берёт сессию в папку, которую сделал Claude Code" test -f "$T/OB/projects/$(cut200 "/home/bob/Projects/$long")-zzz999/g1.jsonl"
check "длинный путь: OA — тоже" test -f "$T/OA/projects/$(cut200 "/Users/alice/work/$long")-abc123/g2.jsonl"
check "длинный путь: папка в каждом Mac одна" sh -c "[ \$(ls '$T/OA/projects' | awk 'length > 200' | wc -l) = 1 ] && [ \$(ls '$T/OB/projects' | awk 'length > 200' | wc -l) = 1 ]"
rm -f "$T/OC/config/sessync/config"; pairs OC '~/code = WORK'
oc now >/dev/null
check "OC: пара добавлена позже — папки переехали" test -f "$T/OC/projects/-Users-carl-code-app/$F1.jsonl" -a ! -e "$T/OC/projects/-Users-carl-work-app"
check "OC: длинная — в ~/code" sh -c "ls '$T/OC/projects' | grep -q '^-Users-carl-code-.*-[a-z0-9]*\$' && find '$T/OC/projects' -name g1.jsonl | grep -q carl-code"
a1=$(tree OA) b1=$(tree OB) c1=$(tree OC)
oa now >/dev/null; ob now >/dev/null; oc now >/dev/null
check "повторный запуск ничего не меняет" test "$a1$b1$c1" = "$(tree OA)$(tree OB)$(tree OC)"

echo "== Хранилище rclone: любое, что понимает rclone"
for m in W X; do mac $m; printf 'STORAGE=rclone\nREMOTE=%s\n' "$T/rclone-remote/sessync" > "$T/$m/config/sessync/config"; done
mkdir -p "$T/rclone-remote"
say W -tmp-rc r1 "через rclone"
check "W: синхронизация через rclone" run W now
run X now >/dev/null
check "X: получил сессию" contains "$T/X/projects/-tmp-rc/r1.jsonl" "через rclone"
check "в хранилище rclone — шифротекст" absent "$T/rclone-remote" "через rclone"
check "status называет хранилище rclone" has X 'rclone' status

echo "== Ничего не пишется за пределы папки проектов"
mkdir -p "$T/s3/bucket8" "$T/outside"
for m in Y Z; do mac $m; setconf $m bucket8; done
say Y -tmp-p8 y1 "обычная сессия"
ln -s "$T/outside" "$T/Y/projects/-tmp-p8/sub"   # ссылка на папку вне projects
run Y now >/dev/null; run Z now >/dev/null
check "ссылка на папку пришла ссылкой" test -L "$T/Z/projects/-tmp-p8/sub"
# файл «под ссылкой» в хранилище — так мог бы сделать только Mac с паролем
at Y "printf 'чужое' | rclone rcat ss:projects/-tmp-p8/sub/evil.txt 2>/dev/null"
check "файл под ссылкой: синхронизация проходит" run Z now
check "через ссылку ничего не записано" test ! -e "$T/outside/evil.txt"
check "в журнале названа причина" grep -q 'ссылка за пределы папки проектов' "$(stf Z sync.log)"
check "обычная сессия рядом пришла" test -f "$T/Z/projects/-tmp-p8/y1.jsonl"
mac Z2; setconf Z2 bucket8   # новый Mac: ссылка и файл под ней приходят за одну синхронизацию
check "ссылка и файл под ней за один раз: синхронизация проходит" run Z2 now
check "за один раз: через ссылку тоже ничего не записано" test ! -e "$T/outside/evil.txt"
ln -s "$T/outside/target.txt" "$T/Z2/projects/-tmp-p8/y2.jsonl"   # на месте будущего файла — ссылка
say Y -tmp-p8 y2 "сессия, которую не надо писать через ссылку"
run Y now >/dev/null
check "файл на месте ссылки: синхронизация проходит" run Z2 now
check "файл на месте ссылки: через неё ничего не записано" test ! -e "$T/outside/target.txt"

echo "== sessync slim: старые сессии облегчаются, оригинал — в хранилище, другие Mac берут облегчённую"
mkdir -p "$T/s3/slimb"
for m in SA SB; do mac $m; setconf $m slimb; done
S1=51111111-1111-4111-8111-111111111111 S2=52222222-2222-4222-8222-222222222222
S3=53333333-3333-4333-8333-333333333333 S4=54444444-4444-4444-8444-444444444444
big() {  # big A project id — a session with long tool output (and a picture), untouched for 60 days
  "$PY" - "$T/$1/projects/$2/$3.jsonl" "$3" <<'PY'
import json, os, sys, time
p, sid = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(p), exist_ok=True)
rows, parent = [], None
for i in range(20):
    u, a, r = f"u{i}-{sid}", f"a{i}-{sid}", f"r{i}-{sid}"
    rows.append({"type": "user", "uuid": u, "parentUuid": parent, "sessionId": sid,
                 "message": {"role": "user", "content": f"вопрос номер {i} про облегчение"}})
    rows.append({"type": "assistant", "uuid": a, "parentUuid": u, "sessionId": sid,
                 "message": {"role": "assistant", "content": [
                     {"type": "text", "text": f"ответ номер {i}"},
                     {"type": "tool_use", "id": f"t{i}", "name": "Bash", "input": {"command": "cat big.log"}}]}})
    out = (f"строка вывода {i} " * 450) + f"спрятано-{sid[:8]}-{i} " + (f"строка вывода {i} " * 450)
    rows.append({"type": "user", "uuid": r, "parentUuid": a, "sessionId": sid,
                 "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"t{i}", "content": out}]},
                 "toolUseResult": {"stdout": out, "stderr": ""}})
    parent = r
rows.append({"type": "user", "uuid": "img-" + sid, "parentUuid": parent, "sessionId": sid,
             "message": {"role": "user", "content": [{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "QUJD" * 5000}}]}})
with open(p, "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
t = time.time() - 60 * 86400
os.utime(p, (t, t))
PY
}
PY=${SESSYNC_PYTHON:-python3}
big SA -tmp-sl $S1; big SA -tmp-sl $S2; big SA -tmp-sl $S3
cp "$T/SA/projects/-tmp-sl/$S1.jsonl" "$T/orig1.jsonl"
say SA -tmp-sl $S4 "свежая сессия, её не облегчать"
run SA now >/dev/null; run SB now >/dev/null
size() { wc -c < "$1" | tr -d ' '; }
s0=$(size "$T/SA/projects/-tmp-sl/$S1.jsonl")
check "slim без включения: выключено" has SA 'Сейчас: выключено' slim
check "--dry-run: говорит, что облегчил бы" has SA 'облегчил бы' slim --dry-run 5
check "--dry-run: файл не тронут" cmp "$T/SA/projects/-tmp-sl/$S1.jsonl" "$T/orig1.jsonl"
check "--dry-run: формат хранилища прежний" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone cat ssk:keycheck' | grep -qx 'format 3'"
check "slim run" has SA 'облегчено: 3' slim run 5
s1=$(size "$T/SA/projects/-tmp-sl/$S1.jsonl")
check "сессия стала легче" test "$s1" -lt "$((s0 / 3))"
check "переписка на месте" contains "$T/SA/projects/-tmp-sl/$S1.jsonl" "вопрос номер 19 про облегчение"
check "ответы на месте" contains "$T/SA/projects/-tmp-sl/$S1.jsonl" "ответ номер 7"
check "картинка заменена пометкой" contains "$T/SA/projects/-tmp-sl/$S1.jsonl" "[sessync slim: image image/png"
check "строк столько же" test "$(lines "$T/SA/projects/-tmp-sl/$S1.jsonl")" = "$(lines "$T/orig1.jsonl")"
check "время файла прежнее (claude -r)" test -z "$(find "$T/SA/projects/-tmp-sl/$S1.jsonl" -newer "$T/orig1.jsonl")"
check "свежая сессия не тронута" test "$(lines "$T/SA/projects/-tmp-sl/$S4.jsonl")" = 1
check "хранилище перешло на формат 4" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone cat ssk:keycheck' | grep -qx 'format 4'"
check "в хранилище — оригинал и метка" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone lsf -R ss:originals; rclone lsf -R ss:slim' | grep -q '$S1.jsonl.zst'"
check "второй раз ничего не облегчается" has SA 'отправлено файлов 0, получено 0' slim run 5
check "B берёт облегчённую версию" run SB now
check "B: тот же файл, что на A" cmp "$T/SA/projects/-tmp-sl/$S1.jsonl" "$T/SB/projects/-tmp-sl/$S1.jsonl"
check "B: ни конфликтов, ни веток" test "$(ls "$T/SB/projects/-tmp-sl" | wc -l | tr -d ' ')" = 4
check "B: второй раз ничего не передаётся" has SB 'отправлено файлов 0, получено 0' now
check "A: второй раз ничего не передаётся" has SA 'отправлено файлов 0, получено 0' now
check "original: оригинал из хранилища — байт в байт" sh -c "$(declare -f ss); T='$T' here='$here'; ss SB original $S1 '$T/orig-out' >/dev/null && cmp '$T/orig-out/-tmp-sl/$S1.jsonl' '$T/orig1.jsonl'"
check "original несуществующей: понятный ответ" has SB 'не облегчалась' original $S4
check "копия текста без картинок — здесь" test -s "$T/SA/cache/sessync/full/-tmp-sl/$S1.jsonl.zst"
check "копия текста меньше облегчённой сессии" test "$(size "$T/SA/cache/sessync/full/-tmp-sl/$S1.jsonl.zst")" -lt "$s1"
check "find --raw находит вырезанное" has SA "$S1" find --raw спрятано-51111111
check "find без --raw вывод инструментов не ищет" has SA 'Ничего не найдено' find спрятано-51111111
check "B: копия текста из своего оригинала" has SB "$S1" find --raw спрятано-51111111

echo "== sessync slim: дописанное на другом Mac, открытая сессия, прерванный запуск, forget"
S5=55555555-5555-4555-8555-555555555555 S6=56666666-6666-4666-8666-666666666666
S7=57777777-7777-4777-8777-777777777777
big SA -tmp-sl2 $S5; big SA -tmp-sl2 $S6; big SA -tmp-sl2 $S7
run SA now >/dev/null; run SB now >/dev/null
say SB -tmp-sl2 $S5 "дописано на B до того, как A облегчил"
check "A облегчает, пока B не синхронизировался (без zstd)" sh -c "$(declare -f ss has); T='$T' here='$here'; SESSYNC_NO_ZSTD=1 has SA 'облегчено' slim run 1"
check "без zstd: оригинал в .xz" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone lsf -R ss:originals' | grep -q '$S5.jsonl.xz'"
check "без zstd: копии текста нет" test ! -e "$T/SA/cache/sessync/full/-tmp-sl2/$S5.jsonl.zst"
check "slim index: копия текста из оригинала .xz" has SA 'Сделано копий текста: 1' slim index
check "slim index: find --raw находит" has SA "$S5" find --raw спрятано-55555555
check "slim index второй раз: делать нечего" has SA 'Сделано копий текста: 0' slim index
check "original из .xz: распаковка и размер" sh -c "$(declare -f ss); T='$T' here='$here'; ss SB original $S5 '$T/orig-out5' >/dev/null && test -s '$T/orig-out5/-tmp-sl2/$S5.jsonl'"
check "B: облегчённая версия и своя строка поверх" run SB now
check "B: своя строка на месте" contains "$T/SB/projects/-tmp-sl2/$S5.jsonl" "дописано на B до того"
run SB now >/dev/null; run SA now >/dev/null
check "A получил строку B" contains "$T/SA/projects/-tmp-sl2/$S5.jsonl" "дописано на B до того"
check "A и B сошлись" cmp "$T/SA/projects/-tmp-sl2/$S5.jsonl" "$T/SB/projects/-tmp-sl2/$S5.jsonl"
check "ни копий, ни веток" test "$(find "$T/SA/projects/-tmp-sl2" "$T/SB/projects/-tmp-sl2" -name '*.jsonl*' | wc -l | tr -d ' ')" = 6
cp "$T/SB/projects/-tmp-sl2/$S6.jsonl" "$T/orig2.jsonl"
check "A облегчает вторую" has SA 'облегчено' slim run 1
check "открытая на B: файл не меняется" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_OPEN_SID=$S6 ss SB now >/dev/null; cmp '$T/SB/projects/-tmp-sl2/$S6.jsonl' '$T/orig2.jsonl'"
check "закрылась — облегчённая версия приходит" sh -c "$(declare -f ss); T='$T' here='$here'; ss SB now >/dev/null; cmp '$T/SA/projects/-tmp-sl2/$S6.jsonl' '$T/SB/projects/-tmp-sl2/$S6.jsonl'"
# прерванный запуск: облегчённая версия уже в хранилище, а здесь ещё оригинал
cp "$T/SB/projects/-tmp-sl2/$S7.jsonl" "$T/orig3.jsonl"
check "A облегчает третью" has SA 'облегчено' slim run 1
cp "$T/orig3.jsonl" "$T/SA/projects/-tmp-sl2/$S7.jsonl"
python3 - "$(stf SA engine/projects.json)" "-tmp-sl2/$S7.jsonl" "$T/orig3.jsonl" <<'PY'
import hashlib, json, os, sys
p, key, orig = sys.argv[1:]
d = json.load(open(p))
n = os.path.getsize(orig)
with open(orig, "rb") as f:
    f.seek(max(0, n - 4096)); sig = hashlib.sha256(f.read()).hexdigest()
d["files"][key] = {"s": n, "sig": sig, "size": -1, "mtime": -1, "base": None}
json.dump(d, open(p, "w"))
PY
check "прерванный запуск: следующий берёт облегчённую из хранилища" run SA now
run SB now >/dev/null
check "прерванный запуск: A и B сошлись" cmp "$T/SA/projects/-tmp-sl2/$S7.jsonl" "$T/SB/projects/-tmp-sl2/$S7.jsonl"
check "прерванный запуск: без копий" test ! -e "$T/SA/projects/-tmp-sl2/$S7.jsonl.conflict1"
check "forget облегчённой" has SA 'Готово' forget $S7 -y
check "forget: копии текста здесь больше нет" test ! -e "$T/SA/cache/sessync/full/-tmp-sl2/$S7.jsonl.zst"
check "forget: метки и оригинала больше нет" sh -c "$(declare -f at); T='$T' here='$here'; ! at SA 'rclone lsf -R ss:originals; rclone lsf -R ss:slim' | grep -qE '$S7.jsonl(.xz|/0)'"
check "forget: оригинал — в корзине" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone lsf -R ss:trash' | grep -q 'originals/.*$S7.jsonl.zst'"
S8=58888888-8888-4888-8888-888888888888
big SA -tmp-sl2 $S8; run SA now >/dev/null; run SB now >/dev/null; ss SA slim run 1 >/dev/null
ss SA forget $S8 -y >/dev/null; run SB now >/dev/null
check "forget облегчённой, на B ещё оригинал: удалён, второй копии в корзине нет" sh -c "$(declare -f at); T='$T' here='$here'; test ! -e '$T/SB/projects/-tmp-sl2/$S8.jsonl' && at SA 'rclone lsf -R ss:trash' | grep -q 'originals/.*$S8' && test \$(at SA 'rclone lsf -R --files-only ss:trash' | grep -v /originals/ | grep -c $S8) = 1"
check "оригиналы старше года удаляются" sh -c "$(declare -f at ss); T='$T' here='$here'; at SA 'rclone mkdir ss:originals/2020-01-01; echo x | rclone rcat ss:originals/2020-01-01/x.xz'; rm -f '$T/SA/state/sessync/originals-cleaned'; ss SA now >/dev/null; ! at SA 'rclone lsf ss:originals' | grep -q 2020-01-01"
check "slim on / off — в настройках" sh -c "$(declare -f ss); T='$T' here='$here'; ss SA slim on 40 >/dev/null && grep -qx SLIM_DAYS=40 '$T/SA/config/sessync/config' && ss SA slim off >/dev/null && grep -qx SLIM_DAYS=0 '$T/SA/config/sessync/config'"
check "английский: slim -h" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_LANG=en ss SA slim | grep -q 'make old sessions lighter'"

echo "== sessync slim on: облегчение в фоновых синхронизациях — понемногу, уступая место"
big SA -tmp-sl3 $S1; big SA -tmp-sl3 $S2; big SA -tmp-sl3 $S3
run SA now >/dev/null
slimmed() { grep -l '\[sessync slim: image' "$T/SA/projects/-tmp-sl3"/*.jsonl 2>/dev/null | wc -l | tr -d ' '; }
ss SA slim on 30 >/dev/null
check "ручной sessync не облегчает" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_WAIT_LOCK=1 ss SA now >/dev/null"
check "ручной sessync: облегчённых 0" test "$(slimmed)" = 0
check "время вышло: облегчена одна" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_SLIM_SECONDS=0.01 ss SA now >/dev/null"
check "время вышло: облегчённых 1" test "$(slimmed)" = 1
check "время вышло: в журнале — продолжится" grep -q 'облегчение продолжится при следующей синхронизации' "$(stf SA run.log)"
: > "$T/yield"
check "ждёт другая синхронизация: ещё одна" sh -c "$(declare -f ss); T='$T' here='$here'; SESSYNC_SLIM_YIELD='$T/yield' ss SA now >/dev/null"
check "ждёт другая синхронизация: облегчённых 2" test "$(slimmed)" = 2
check "следующая фоновая — остальные" run SA now
check "фоновая: облегчены все" test "$(slimmed)" = 3
ss SA slim off >/dev/null

echo "== sessync slim и имена папок: облегчённое переезжает вместе с меткой и оригиналом"
printf '/tmp/sl = SL\n' >> "$T/SA/config/sessync/config"; printf '/tmp/moved = SL\n' >> "$T/SB/config/sessync/config"
before=$(cat "$T/SA/projects/-tmp-sl/$S1.jsonl" | cksum)
run SA now >/dev/null; run SB now >/dev/null; run SA now >/dev/null; run SB now >/dev/null
check "B: облегчённая сессия — в папке этого Mac" cmp "$T/SA/projects/-tmp-sl/$S1.jsonl" "$T/SB/projects/-tmp-moved/$S1.jsonl"
check "B: прежней папки нет" sh -c "! ls '$T/SB/projects/-tmp-sl' 2>/dev/null | grep -q ."
check "A: сессия осталась облегчённой" test "$(cat "$T/SA/projects/-tmp-sl/$S1.jsonl" | cksum)" = "$before"
check "метки и оригиналы — под именем, прежних нет" sh -c "$(declare -f at); T='$T' here='$here'; at SA 'rclone lsf -R --files-only ss:originals; echo; rclone lsf -R --files-only ss:slim' > '$T/so.txt'; [ \$(grep -c '@SL/5' '$T/so.txt') = 6 ] && ! grep -q -- '-tmp-sl/' '$T/so.txt'"
check "original после переезда — байт в байт" sh -c "$(declare -f ss); T='$T' here='$here'; ss SB original $S1 '$T/orig-moved' >/dev/null && cmp '$T/orig-moved/-tmp-moved/$S1.jsonl' '$T/orig1.jsonl'"
check "B: find --raw находит вырезанное" has SB "$S1" find --raw спрятано-51111111
check "после переезда ничего не передаётся" has SA 'отправлено файлов 0, получено 0' now
big SA -tmp-sl "${S1%1}a"; run SA now >/dev/null
check "slim run с именами папок" has SA 'облегчено: 1' slim run 5
run SB now >/dev/null
check "B берёт облегчённую в свою папку" cmp "$T/SA/projects/-tmp-sl/${S1%1}a.jsonl" "$T/SB/projects/-tmp-moved/${S1%1}a.jsonl"

echo "== sessync slim и имена папок: переезд, оборванный на полпути, и forget --now"
kept() { at "$1" "rclone lsf -R --files-only ss:slim; rclone lsf -R --files-only ss:originals" | sort; }
bigat() {  # bigat Mac папка id — облегчаемая сессия, папка названа в ней самой
  local d f; d=$(printf %s "$2" | sed 's/[^A-Za-z0-9]/-/g'); f="$T/$1/projects/$d/$3.jsonl"
  big "$1" "$d" "$3"; sed "s|\"sessionId\"|\"cwd\":\"$2\",\"sessionId\"|" "$f" > "$T/bigat"; cat "$T/bigat" > "$f"
  touch -t 202601010000 "$f"
}
ka() { HOME=/Users/alice ss KA "$@"; }
kb() { HOME=/home/bob ss KB "$@"; }
SK=58888888-8888-4888-8888-888888888888
mkdir -p "$T/s3/slimk"; mac KA; setconf KA slimk
bigat KA /Users/alice/work/app $SK; ka now >/dev/null; ka slim run 5 >/dev/null
check "облегчена под прежним именем" test "$(kept KA | grep -c 'work-app/')" = 2
cp -R "$T/KA" "$T/KA0"; cp -R "$T/s3/slimk" "$T/slimk0"; was=$(cksum < "$T/KA/projects/-Users-alice-work-app/$SK.jsonl")
for step in $(seq 1 ${STEPS:-40}); do
  PB=slimk$step; mkdir -p "$T/s3/$PB"; cp -R "$T/slimk0/." "$T/s3/$PB/"; rm -rf "$T/KA"; cp -R "$T/KA0" "$T/KA"
  pairs KA '~/work = WORK'
  echo "$step" > "$T/kill"; (here="$T/killer/src"; ka now) >/dev/null 2>&1; rc=$?
  left=$(cat "$T/kill" 2>/dev/null); rm -f "$T/kill"
  ka now >/dev/null; ka now >/dev/null
  ok=1; [ "$(kept KA | grep -c '@WORK-app/')" = 2 ] && [ "$(kept KA | grep -c .)" = 2 ] || ok=0
  [ "$(keys KA)" = "@WORK-app/$SK.jsonl" ] && [ "$(cksum < "$T/KA/projects/-Users-alice-work-app/$SK.jsonl")" = "$was" ] || ok=0
  check "облегчённая, обрыв после записи №$step (код $rc): переезд доведён, старых меток и оригиналов нет" test $ok = 1
  ka forget $SK --now -y > "$T/now.txt" 2>&1
  check "облегчённая, обрыв №$step: forget --now — ни метки, ни оригинала" test -z "$(kept KA)" -a -n "$(grep насовсем "$T/now.txt")"
  [ -z "$left" ] || break
done
check "облегчённая: обрывы проверены до самого конца" test -n "$left"
# оборвано, и сразу forget --now: переезд ещё не доведён
for step in 1 2 3 4; do
  PB=slimn$step; mkdir -p "$T/s3/$PB"; cp -R "$T/slimk0/." "$T/s3/$PB/"; rm -rf "$T/KA"; cp -R "$T/KA0" "$T/KA"
  pairs KA '~/work = WORK'; echo "$step" > "$T/kill"; (here="$T/killer/src"; ka now) >/dev/null 2>&1; rm -f "$T/kill"
  ka forget $SK --now -y >/dev/null 2>&1
  check "обрыв №$step и сразу forget --now: в хранилище ничего" test -z "$(kept KA)$(keys KA)"
done
# оригинал остался без метки: forget --now находит и его
PB=slimo; mkdir -p "$T/s3/$PB"; cp -R "$T/slimk0/." "$T/s3/$PB/"; rm -rf "$T/KA"; cp -R "$T/KA0" "$T/KA"; setconf KA $PB
at KA 'rclone delete ss:slim'
check "оригинал без метки: подготовлен" test "$(kept KA | grep -c "$SK")" = 1
ka forget $SK --now -y >/dev/null 2>&1
check "оригинал без метки: forget --now удаляет и его" test -z "$(kept KA)$(keys KA)"
# в хранилище сессия под обоими именами, а здесь её нет: forget --now удаляет обе
PB=slimt; mkdir -p "$T/s3/$PB"; rm -rf "$T/KA" "$T/KB"; mac KA; mac KB; mac KC; setconf KA $PB; setconf KB $PB
tell KB $SK /home/bob/Projects/app "версия B"; kb now >/dev/null
tell KA $SK /Users/alice/work/app "версия A, другая"; pairs KA '~/work = WORK'; ka now >/dev/null
check "под обоими именами: подготовлено" test "$(keys KA | grep -c "$SK")" = 2
pairs KC '~/Projects = WORK'; HOME=/home/bob ss KC forget $SK --now -y >/dev/null 2>&1
check "под обоими именами: forget --now удаляет обе" test -z "$(keys KA)"
# оригинал не удаляется — «насовсем» не сказано; следующая синхронизация доводит
PB=slimf; mkdir -p "$T/s3/$PB"; cp -R "$T/slimk0/." "$T/s3/$PB/"; rm -rf "$T/KA"; cp -R "$T/KA0" "$T/KA"; pairs KA '~/work = WORK'; ka now >/dev/null
mkdir -p "$T/refuse/src/bin"; ln -s "$here/lib" "$T/refuse/src/lib"
cat > "$T/refuse/rclone" <<EOF
#!/bin/bash
case "\$1 \$*" in delete*ss:originals*) echo "отказано" >&2; exit 1 ;; esac
exec "$real" "\$@"
EOF
chmod +x "$T/refuse/rclone"
sed "s|^export PATH=\"|&$T/refuse:|" "$here/bin/sessync" > "$T/refuse/src/bin/sessync"; chmod +x "$T/refuse/src/bin/sessync"
(here="$T/refuse/src"; ka forget $SK --now -y) > "$T/now.txt" 2>&1
check "оригинал не удалился: «насовсем» не сказано" absent "$T/now.txt" "насовсем"
check "оригинал не удалился: метка на месте" test "$(kept KA | grep -c "$SK")" = 2
ka now >/dev/null
check "следующая синхронизация доводит удаление" test -z "$(kept KA)$(keys KA)"
# под новым именем уже другая версия той же сессии: облегчённая или нет
for other in облегчённая полная; do
  PB=slimm-$other; [ $other = полная ] && PB=slimmf || PB=slimms
  mkdir -p "$T/s3/$PB"; rm -rf "$T/KA" "$T/KB"; mac KA; mac KB; setconf KA $PB; setconf KB $PB
  bigat KB /home/bob/Projects/app $SK; tell KB $SK /home/bob/Projects/app "строка B"; touch -t 202601010000 "$T/KB/projects/-home-bob-Projects-app/$SK.jsonl"
  kb now >/dev/null; kb slim run 5 >/dev/null
  bigat KA /Users/alice/work/app $SK; tell KA $SK /Users/alice/work/app "строка A"; tell KA $SK /Users/alice/work/app "ещё A"; touch -t 202601010000 "$T/KA/projects/-Users-alice-work-app/$SK.jsonl"
  pairs KA '~/work = WORK'; ka now >/dev/null; [ $other = полная ] || ka slim run 5 >/dev/null
  pairs KB '~/Projects = WORK'; kb now >/dev/null; ka now >/dev/null; kb now >/dev/null; ka now >/dev/null
  check "под новым именем $other: прежних меток и оригиналов нет" sh -c "$(declare -f at kept); T='$T' here='$here'; kept KA | grep -q '@WORK-app/$SK' && ! kept KA | grep -q Projects"
  [ $other = полная ] || check "под новым именем $other: прежний оригинал — в корзине" sh -c "$(declare -f at); T='$T' here='$here'; at KA 'rclone lsf -R --files-only ss:trash' | grep -q 'originals/.*Projects-app/$SK'"
  for m in KA KB; do for t in "строка A" "ещё A" "строка B"; do check "под новым именем $other: $m: «${t}» цела" grep -rqF "$t" "$T/$m/projects"; done; done
  check "под новым именем $other: forget --now" ka forget $SK --now -y
  check "под новым именем $other: оригиналов забытой нигде нет" sh -c "$(declare -f at); T='$T' here='$here'; ! at KA 'rclone lsf -R --files-only ss:originals; rclone lsf -R --files-only ss:slim; rclone lsf -R --files-only ss:trash' | grep -q '$SK'"
done

echo "== English"
en() { SESSYNC_LANG=en ss "$@"; }
check "английский: итог синхронизации" sh -c "$(declare -f ss en); T='$T' here='$here'; en A now | grep -q 'Done in'"
check "английский: status" sh -c "$(declare -f ss en); T='$T' here='$here'; en A status | grep -q 'Automatic sync: on'"
check "английский: поиск" sh -c "$(declare -f ss en); T='$T' here='$here'; en A find нетакогослова | grep -q 'Nothing found'"
check "английский: справка" sh -c "$(declare -f ss en); T='$T' here='$here'; en A help | grep -q 'sync now'"
check "английский: журнал движка" sh -c "$(declare -f ss en); T='$T' here='$here'; say() { :; }; printf '{\"type\":\"user\"}\n' >> '$T/A/projects/-tmp-p1/s1.jsonl'; en A now >/dev/null; grep -q 'appended' '$(stf A sync.log)'"

echo "== Повтор, если синхронизацию запросили, пока она шла"
mkdir "$(stf A lock)"
check "занято: выходит сразу и без ошибки" has A 'пройдёт ещё раз' now
check "занято: просьба повторить записана" test -f "$(stf A again)"
rmdir "$(stf A lock)"
check "следующая синхронизация проходит" run A now
check "и снимает просьбу" test ! -e "$(stf A again)"
check "блокировка снята" test ! -e "$(stf A lock)"
mkdir "$(stf A lock)"; (exec -a sessync-holder sleep 60) & holder=$!
echo $holder > "$(stf A lock)/pid"
age_lock() { "${SESSYNC_PYTHON:-python3}" -I -c 'import os, sys, time; t = time.time() - float(sys.argv[2]) * 3600; os.utime(sys.argv[1], (t, t))' "$(stf A lock)" "$1"; }
age_lock 4
check "блокировка живого хозяина 4 ч не снимается: вторая синхронизация не встаёт рядом" has A 'пройдёт ещё раз' now
check "идёт дольше 3 ч — это видно в статусе" grep -q 'идёт дольше 3 ч' "$(stf A error)"
rm -f "$(stf A error)"
kill $holder; wait $holder 2>/dev/null
check "хозяина нет — блокировку снимает следующая синхронизация" run A now
check "и после себя убирает" test ! -e "$(stf A lock)"
mkdir "$(stf A lock)"; (exec -a sessync-holder sleep 60) & holder=$!; echo $holder > "$(stf A lock)/pid"; age_lock 25
check "блокировку старше суток снимает и при живом хозяине (завис)" run A now
kill $holder; wait $holder 2>/dev/null
mkdir "$(stf A lock)"; echo 1 > "$(stf A lock)/pid"
check "чужую блокировку при выходе не снимает" sh -c "CLAUDE_CONFIG_DIR='$T/A' XDG_CONFIG_HOME='$T/A/config' XDG_STATE_HOME='$T/A/state' bash -c \"source '$here/bin/sessync' version >/dev/null; release_lock\"; test -d '$(stf A lock)'"
rm -rf "$(stf A lock)"

echo "== Настройки Claude Code: не возить, все, выбранные части"
mkdir -p "$T/s3/bset"
cfgset() { mac "$1"; setconf "$1" bset; [ -z "${2:-}" ] || echo "SETTINGS=$2" >> "$T/$1/config/sessync/config"; }
nst() { at "$1" "rclone lsf -R --files-only ss:settings 2>/dev/null"; }                 # settings in the storage
nhas() { nst "$1" | grep -qxF -- "$2"; }
jqs() { jq -e "$2" "$T/$1/settings.json"; }
fill() {  # fill Mac — settings with secrets, a cache and a link
  local d="$T/$1"
  mkdir -p "$d/skills/s/node_modules/x" "$d/skills/s/scripts" "$d/agents" "$d/plugins/cache"
  echo "правила $1" > "$d/CLAUDE.md"
  echo "навык" > "$d/skills/s/SKILL.md"; echo "KEY=тайна" > "$d/skills/s/.env"; echo "{}" > "$d/skills/s/google-credentials.json"
  printf '#!/bin/sh\necho ok\n' > "$d/skills/s/scripts/run.sh"; echo x > "$d/skills/s/node_modules/x/i.js"
  ln -s /etc/hosts "$d/skills/s/link"
  echo "агент 1" > "$d/agents/a1.md"; echo "агент 2" > "$d/agents/a2.md"; echo "агент 3" > "$d/agents/a3.md"
  echo '{"env": {"K": "local"}}' > "$d/settings.local.json"
  echo '{"installPath": "/x"}' > "$d/plugins/installed_plugins.json"; echo кэш > "$d/plugins/cache/f"
  echo "не настройка" > "$d/todo.txt"
}
cfgset SNA; fill SNA; say SNA -tmp-n n1 "сессия настроек"
check "по умолчанию: синхронизация проходит" run SNA now
check "по умолчанию: настройки в хранилище не попали" test -z "$(nst SNA)"
check "по умолчанию: status говорит, что не возятся" has SNA 'Настройки Claude Code: не синхронизируются' status
check "неизвестная часть: отказ" not run SNA settings skils
check "неизвестная часть: названа" has SNA 'нет такой части настроек: skils' settings skils
check "один .env без частей: отказ" not run SNA settings .env
check "после отказа выбор прежний" sh -c "! grep -q '^SETTINGS=' '$T/SNA/config/sessync/config'"
check "settings all записан в config" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNA settings all && grep -qx SETTINGS=all '$T/SNA/config/sessync/config' && grep -qx BUCKET=bset '$T/SNA/config/sessync/config'"
check "settings называет, что не едет: ключ" has SNA 'похоже на ключ: skills/s/.env' settings
check "settings называет, что не едет: ссылка" has SNA 'ссылка: skills/s/link' settings
check "status называет режим" has SNA 'синхронизируются — all' status
check "все: отправка" run SNA now
check "все: в хранилище ровно выбранное" test "$(nst SNA | LC_ALL=C sort | tr '\n' ' ')" = "CLAUDE.md agents/a1.md agents/a2.md agents/a3.md skills/s/SKILL.md skills/s/scripts/run.sh "
check "все: в хранилище нет открытого текста и имён" sh -c "! grep -rqF 'правила SNA' '$T/s3/bset' && ! find '$T/s3/bset' | grep -q CLAUDE"
check "без изменений ничего не передаётся" has SNA 'отправлено файлов 0, получено 0' now
check "и во второй раз" has SNA 'отправлено файлов 0, получено 0' now
cfgset SNB all; run SNB now >/dev/null
check "все: пришло на второй Mac" sh -c "cmp '$T/SNA/CLAUDE.md' '$T/SNB/CLAUDE.md' && cmp '$T/SNA/skills/s/SKILL.md' '$T/SNB/skills/s/SKILL.md' && test -f '$T/SNB/agents/a3.md'"
check "новый скрипт исполняемый" test -x "$T/SNB/skills/s/scripts/run.sh"
check "в новом хранилище формат прежний: 3" sh -c "$(declare -f at); T='$T' here='$here'; at SNA 'rclone cat ssk:keycheck' | grep -qx 'format 3'"
cfgset SNC "CLAUDE.md,agents"; run SNC now >/dev/null
check "части: выбранное пришло" test -f "$T/SNC/CLAUDE.md" -a -f "$T/SNC/agents/a1.md"
check "части: остального нет" test ! -e "$T/SNC/skills"
check "части: status их называет" has SNC 'синхронизируются — CLAUDE.md,agents' status
cfgset SNO; run SNO now >/dev/null
check "не возить: на этот Mac ничего не пришло" test ! -e "$T/SNO/CLAUDE.md" -a ! -e "$T/SNO/agents"
check "не возить: сессии приходят как раньше" test -f "$T/SNO/projects/-tmp-n/n1.jsonl"
run SNC settings agents >/dev/null; run SNC now >/dev/null   # one file of several: the >50% stop is not what saves it
check "снятый с выбора файл нигде не удалён" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; test -f '$T/SNC/CLAUDE.md' && nhas SNC CLAUDE.md"
run SNC settings CLAUDE.md >/dev/null; run SNC now >/dev/null
check "снятая с выбора часть нигде не удалена" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; test -f '$T/SNC/agents/a1.md' && nhas SNC agents/a1.md"
echo SETTINGS=всё >> "$T/SNC/config/sessync/config"
check "ошибка в config: синхронизация сообщает" not run SNC now
check "ошибка в config: фоновая синхронизация оставляет её в статусе" grep -q "настройки не синхронизированы" "$(stf SNC error)"
check "ошибка в config: status её называет" has SNC 'ошибка в config — нет такой части настроек: всё' status
check "ошибка в config: сессии всё равно синхронизированы" grep -q "$(date +%F)" "$(stf SNC last)"
run SNC settings CLAUDE.md >/dev/null
check "исправленный выбор снимает ошибку" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNC now && test ! -e '$(stf SNC error)'"

echo "== Настройки: явный выбор секретов и plugins"
run SNA settings all plugins settings.local.json .env >/dev/null
check "значение в config — короткое" grep -qx 'SETTINGS=all,plugins,settings.local.json,.env' "$T/SNA/config/sessync/config"
run SNA now >/dev/null
check "по явному выбору — в хранилище" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; nhas SNA skills/s/.env && nhas SNA skills/s/google-credentials.json && nhas SNA settings.local.json && nhas SNA plugins/cache/f"
check "node_modules и ссылки не едут никогда" sh -c "$(declare -f at nst); T='$T' here='$here'; ! nst SNA | grep -q -e node_modules -e link"
run SNB now >/dev/null
check "Mac без явного выбора их не берёт" test ! -e "$T/SNB/skills/s/.env" -a ! -e "$T/SNB/settings.local.json" -a ! -e "$T/SNB/plugins"
run SNA settings all >/dev/null; run SNA now >/dev/null

echo "== Настройки: правка едет, конфликт — копией"
sleep 1; echo "правила v2" > "$T/SNB/CLAUDE.md"
run SNB now >/dev/null; run SNA now >/dev/null
check "правка пришла на другой Mac" contains "$T/SNA/CLAUDE.md" "правила v2"
check "и без копий" sh -c "! ls '$T/SNA'/CLAUDE.md.conflict* 2>/dev/null"
echo "ранняя правка A" > "$T/SNA/CLAUDE.md"; touch -t 202001010000 "$T/SNA/CLAUDE.md"
echo "поздняя правка B" > "$T/SNB/CLAUDE.md"
run SNB now >/dev/null; run SNA now >/dev/null
check "конфликт: под именем — более новая версия" contains "$T/SNA/CLAUDE.md" "поздняя правка B"
check "конфликт: другая — рядом копией" contains "$T/SNA/CLAUDE.md.conflict1" "ранняя правка A"
check "конфликт: виден в status и строке статуса" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNA status | grep -q 'Конфликтов: 1' && ss SNA statusline | grep -q 'конфликт 1'"
check "конфликт: conflicts называет копию" has SNA 'CLAUDE.md.conflict1' conflicts
echo "правка B, старее" > "$T/SNB/CLAUDE.md"; run SNB now >/dev/null
echo "правка A, новее" > "$T/SNA/CLAUDE.md"; touch -t 203001010000 "$T/SNA/CLAUDE.md"
run SNA now >/dev/null; run SNB now >/dev/null
check "конфликт: здешняя новее — остаётся и уходит на другой Mac" contains "$T/SNB/CLAUDE.md" "правка A, новее"
check "конфликт: версия хранилища — копией" contains "$T/SNA/CLAUDE.md.conflict2" "правка B, старее"
check "копии в хранилище не едут" sh -c "$(declare -f at nst); T='$T' here='$here'; ! nst SNA | grep -q conflict"
check "conflicts --delete убирает копии настроек" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNA conflicts --delete && ! ls '$T/SNA'/CLAUDE.md.conflict* 2>/dev/null && ss SNA conflicts | grep -q 'Конфликтов нет'"
cfgset SND all; echo "свои правила D" > "$T/SND/CLAUDE.md"; touch -t 203101010000 "$T/SND/CLAUDE.md"
run SND now >/dev/null
check "новый Mac: под именем — версия хранилища, даже если своя новее" contains "$T/SND/CLAUDE.md" "правка A, новее"
check "новый Mac: своя версия осталась копией" contains "$T/SND/CLAUDE.md.conflict1" "свои правила D"
run SNB now >/dev/null
check "новый Mac не переписал настройки других" contains "$T/SNB/CLAUDE.md" "правка A, новее"

echo "== Настройки: удаление, корзина, массовое удаление"
rm "$T/SNA/agents/a1.md"
check "удаление одного файла синхронизируется" run SNA now
check "удалённый файл — в корзине" has SNA 'settings/agents/a1.md' trash
run SNB now >/dev/null
check "на другом Mac он тоже удалён" test ! -e "$T/SNB/agents/a1.md"
check "restore возвращает его" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNB restore agents/a1.md && grep -q 'агент 1' '$T/SNB/agents/a1.md'"
check "restore: уже есть — не переписывает" has SNB 'Уже есть на этом Mac: settings/agents/a1.md' restore agents/a1.md
check "restore: нет в корзине — отказ" not run SNB restore agents/нетакого
run SNB now >/dev/null; run SNA now >/dev/null
check "вернувшийся файл снова на другом Mac" contains "$T/SNA/agents/a1.md" "агент 1"
rm "$T/SNA/agents/a2.md"; echo "агент 2, правка B" > "$T/SNB/agents/a2.md"
run SNB now >/dev/null; run SNA now >/dev/null
check "удалён здесь, изменён там — остаётся изменённый" contains "$T/SNA/agents/a2.md" "правка B"
wipe() { rm -r "$T/SNA/agents" "$T/SNA/skills"; }
wipe; say SNA -tmp-n n2 "сессия рядом с удалением"
check "пропало больше половины настроек: остановка" not run SNA now
check "в ошибке — настройки и подсказка" contains "$(stf SNA error)" "настройки остановлены: слишком много удалений — sessync deletes"
check "в хранилище всё на месте" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; nhas SNA agents/a1.md && nhas SNA skills/s/SKILL.md"
run SNB now >/dev/null
check "сессии при этом синхронизируются" test -f "$T/SNB/projects/-tmp-n/n2.jsonl"
check "deletes: речь о настройках, файлы названы" sh -c "$(declare -f ss); T='$T' here='$here'; out=\$(ss SNA deletes); echo \"\$out\" | grep -q 'Речь о настройках' && echo \"\$out\" | grep -q agents/a1.md"
check "deletes --undo возвращает настройки" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNA deletes --undo && test -f '$T/SNA/agents/a1.md' && test -f '$T/SNA/skills/s/SKILL.md' && test ! -e '$(stf SNA error)' && test ! -e '$(stf SNA deletes-stop)'"
wipe; run SNA now >/dev/null
check "deletes --apply удаляет настройки" sh -c "$(declare -f ss at nst); T='$T' here='$here'; ss SNA deletes --apply; ! nst SNA | grep -q agents"
check "удалённое --apply — в корзине" has SNA 'settings/agents/a3.md' trash
check "другой Mac тоже спрашивает" not run SNB now
check "другой Mac: ничего не удалено" test -f "$T/SNB/agents/a3.md"
check "другой Mac: deletes называет, где удалили" has SNB 'на другом Mac' deletes
check "другой Mac: --apply" sh -c "$(declare -f ss); T='$T' here='$here'; ss SNB deletes --apply; ! find '$T/SNB/agents' '$T/SNB/skills' -type f | grep -q ."
run SNB settings off >/dev/null; rm "$T/SNB/CLAUDE.md"; run SNB now >/dev/null
check "выключено: удаление здесь хранилища не касается" nhas SNB CLAUDE.md
echo "своё" > "$T/SNB/CLAUDE.md"; run SNB settings all >/dev/null; run SNB now >/dev/null
check "включено снова: своя версия не потеряна, хранилище не переписано" sh -c "grep -q 'правка A, новее' '$T/SNB/CLAUDE.md' && grep -q своё '$T/SNB/CLAUDE.md.conflict1'"
run SNB settings off >/dev/null; rm "$T/SNB/CLAUDE.md"; run SNB now >/dev/null; run SNB settings all >/dev/null; run SNB now >/dev/null
check "удалённое, пока выключено, после включения вернулось" contains "$T/SNB/CLAUDE.md" "правка A, новее"

echo "== Настройки: settings.json — пути, хуки sessync, срок хранения, ошибки"
mkdir -p "$T/s3/bpath"
for m in SPA SPB; do mac $m; setconf $m bpath; echo SETTINGS=all >> "$T/$m/config/sessync/config"; done
spa() { HOME=/Users/alice ss SPA "$@"; }
spb() { HOME=/home/bob ss SPB "$@"; }
own() { printf '{"hooks": [{"type": "command", "command": "[ -x %s ] && %s hook %s || true"}]}' "$1" "$1" "$2"; }
cat > "$T/SPA/settings.json" <<JSON
{"model": "opus", "cleanupPeriodDays": 36500, "env": {"P": "/Users/alice/bin:/Users/alicex/bin"},
 "hooks": {"SessionStart": [$(own /Users/alice/.local/bin/sessync start), {"hooks": [{"type": "command", "command": "/Users/alice/hook.sh"}]}],
           "SessionEnd": [$(own /Users/alice/.local/bin/sessync end)]}}
JSON
cat > "$T/SPB/settings.json" <<JSON
{"cleanupPeriodDays": 40000, "hooks": {"SessionStart": [$(own /opt/homebrew/bin/sessync start)], "SessionEnd": [$(own /opt/homebrew/bin/sessync end)]}}
JSON
spa now >/dev/null
check "в хранилище — без хуков sessync и срока хранения" sh -c "$(declare -f at); T='$T' here='$here'; at SPA 'rclone cat ss:settings/settings.json' > '$T/spa.json'; ! grep -q -e sessync -e cleanupPeriodDays '$T/spa.json' && grep -q '/Users/alice/hook.sh' '$T/spa.json'"
spb now >/dev/null
check "Mac, где были только хуки sessync: настройки пришли без конфликта" sh -c "jq -e '.model == \"opus\"' '$T/SPB/settings.json' && ! ls '$T/SPB'/settings.json.conflict* 2>/dev/null"
check "пути — под своей домашней папкой, похожее имя не тронуто" jqs SPB '.env.P == "/home/bob/bin:/Users/alicex/bin"'
check "чужой хук пришёл, его путь переведён" jqs SPB '[.hooks.SessionStart[].hooks[].command] | index("/home/bob/hook.sh") != null'
check "хуки sessync — свои, по одному, а не другого Mac" jqs SPB '[.hooks[][].hooks[].command | select(test("sessync hook"))] | length == 2 and all(startswith("[ -x /opt/homebrew/bin/sessync ]"))'
check "срок хранения — свой" jqs SPB '.cleanupPeriodDays == 40000'
check "прежний settings.json сохранён" sh -c "ls '$T/SPB'/settings.json.bak-sessync-* >/dev/null"
pahas() { spa now | grep -q 'отправлено файлов 0, получено 0'; }
check "и ничего не гоняется туда-сюда" sh -c "$(declare -f ss spa spb pahas); T='$T' here='$here'; spb now >/dev/null; pahas"
jq '.model = "sonnet" | .env.Q = "/home/bob/q"' "$T/SPB/settings.json" > "$T/pb.json"; cat "$T/pb.json" > "$T/SPB/settings.json"
spb now >/dev/null; spa now >/dev/null
check "правка пришла обратно с путём первого Mac" jqs SPA '.model == "sonnet" and .env.Q == "/Users/alice/q"'
check "у первого хуки sessync на месте" jqs SPA '[.hooks[][].hooks[].command | select(test("^\\[ -x /Users/alice/.local/bin/sessync"))] | length == 2'
cp "$T/SPA/settings.json" "$T/spa.good"; printf '{"model": сломано' > "$T/SPA/settings.json"
spa now >/dev/null 2>&1
check "settings.json с ошибкой не тронут" grep -q сломано "$T/SPA/settings.json"
check "и в хранилище прежний" sh -c "$(declare -f at); T='$T' here='$here'; at SPA 'rclone cat ss:settings/settings.json' | grep -q sonnet"
rm "$T/SPA/settings.json"; echo "правила" > "$T/SPA/CLAUDE.md"; spa now >/dev/null
check "потерянный settings.json возвращается, а не удаляется везде" jqs SPA '.model == "sonnet"'
printf '{"model": сломано' > "$T/SPB/settings.local.json"; echo SETTINGS=all,settings.local.json >> "$T/SPB/config/sessync/config"
echo "агент" > "$T/SPB/CLAUDE.md.tmp"; mkdir -p "$T/SPB/agents"; mv "$T/SPB/CLAUDE.md.tmp" "$T/SPB/agents/z.md"
check "ошибка в JSON одного файла не держит остальные" sh -c "$(declare -f ss spb at nst nhas); T='$T' here='$here'; spb now; nhas SPB agents/z.md && ! nhas SPB settings.local.json"
check "пропущенный файл назван в журнале" contains "$(stf SPB sync.log)" "settings.local.json: ошибка в JSON"
echo '{"env": {"A": "1"}}' > "$T/SPB/settings.local.json"; spb now >/dev/null
printf '{"env": сломано' > "$T/SPB/settings.local.json"; spb now >/dev/null
check "ошибка в уже отправленном файле — не удаление" nhas SPB settings.local.json

mkdir -p "$T/dots/skills/k" "$T/s3/blink"; echo "из dotfiles" > "$T/dots/skills/k/SKILL.md"
for m in SLA SLB; do mac $m; setconf $m blink; echo SETTINGS=all >> "$T/$m/config/sessync/config"; done
ln -s "$T/dots/skills" "$T/SLA/skills"; mkdir -p "$T/SLA/agents"; echo 1 > "$T/SLA/agents/x.md"; echo 2 > "$T/SLA/agents/y.md"
run SLA now >/dev/null; run SLB now >/dev/null
check "часть-ссылка (dotfiles) едет содержимым" contains "$T/SLB/skills/k/SKILL.md" "из dotfiles"
echo "правка SLB" > "$T/SLB/skills/k/SKILL.md"; run SLB now >/dev/null; run SLA now >/dev/null
check "правка пишется в папку по ссылке, ссылка цела" sh -c "test -L '$T/SLA/skills' && grep -q 'правка SLB' '$T/dots/skills/k/SKILL.md'"
mv "$T/dots" "$T/dots.away"; run SLA now >/dev/null
check "папка по ссылке пропала (диск не подключён) — не удаление" nhas SLA skills/k/SKILL.md
mv "$T/dots.away" "$T/dots"
echo "чужой файл" > "$T/victim"; rm "$T/SLB/agents/x.md"; ln -s "$T/victim" "$T/SLB/agents/x.md"
echo "новое" > "$T/SLA/agents/x.md"; run SLA now >/dev/null; run SLB now >/dev/null
check "сквозь ссылку внутри части не пишем" contains "$T/victim" "чужой файл"
check "и файл в хранилище цел" nhas SLB agents/x.md
echo "чужие слова" > "$T/evil"
at SLA "rclone copyto '$T/evil' ss:settings/projects/evil.jsonl && rclone copyto '$T/evil' ss:settings/skills/k/.env" 2>/dev/null
run SLB now >/dev/null
check "лишнее в хранилище (не часть настроек, секрет) не принимается" test ! -e "$T/SLB/projects/evil.jsonl" -a ! -e "$T/SLB/skills/k/.env"

# папка-ссылка внутри части: файл по этому пути из хранилища не пишется в чужую папку
mkdir -p "$T/outside" "$T/SLB/skills/k"; ln -s "$T/outside" "$T/SLB/skills/k/ref"
echo "сквозь папку" > "$T/evil"; at SLA "rclone copyto '$T/evil' ss:settings/skills/k/ref/deep/f.md && rclone copyto '$T/evil' ss:settings/skills/k/ref/f.md" 2>/dev/null
run SLB now >/dev/null
check "сквозь папку-ссылку внутри части не пишем" test -z "$(ls -A "$T/outside")"
check "и файлы в хранилище целы" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; nhas SLB skills/k/ref/f.md && nhas SLB skills/k/ref/deep/f.md"
check "restore сквозь папку-ссылку не пишет" sh -c "! python3 -I '$here/lib/settings.py' put skills/k/ref/f.md '$T/evil' '$T/SLB' --home /h --canon /h && test -z \"\$(ls -A '$T/outside')\""

echo "== Настройки: settings.json — ссылка на файл с другим именем, прежние версии — не без предела"
mkdir -p "$T/s3/bbak" "$T/dots2"
for m in SBA SBB; do mac $m; setconf $m bbak; echo SETTINGS=all >> "$T/$m/config/sessync/config"; done
echo '{"cleanupPeriodDays": 36500, "model": "opus"}' > "$T/dots2/claude.json"; rm "$T/SBA/settings.json"; ln -s "$T/dots2/claude.json" "$T/SBA/settings.json"
run SBA now >/dev/null; run SBB now >/dev/null
jq '.model = "haiku"' "$T/SBB/settings.json" > "$T/sbb.json"; cat "$T/sbb.json" > "$T/SBB/settings.json"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do echo "$i" > "$T/dots2/claude.json.bak-sessync-202001$i-000000"; done
echo "своя" > "$T/dots2/claude.json.bak-sessync-моя"; echo "чужая" > "$T/dots2/other.json.bak-sessync-20200101-000000"
run SBB now >/dev/null; run SBA now >/dev/null
check "ссылка цела, правка — в файле по ней" sh -c "test -L '$T/SBA/settings.json' && jq -e '.model == \"haiku\"' '$T/dots2/claude.json'"
check "прежняя версия сохранена рядом с файлом" sh -c "grep -l opus '$T/dots2'/claude.json.bak-sessync-2*"
check "прежних версий — последние 10" test "$(ls "$T/dots2" | grep -c '^claude.json.bak-sessync-2')" = 10
check "убраны самые старые" test ! -e "$T/dots2/claude.json.bak-sessync-20200103-000000" -a -e "$T/dots2/claude.json.bak-sessync-20200104-000000"
check "другие файлы рядом не тронуты" test -e "$T/dots2/claude.json.bak-sessync-моя" -a -e "$T/dots2/other.json.bak-sessync-20200101-000000"

echo "== Настройки: секреты по имени; правка другого Mac между сверкой и отправкой"
mkdir -p "$T/SBA/skills/s/secrets" "$T/SBA/skills/s/tokens"
echo k > "$T/SBA/skills/s/secrets/key.txt"; echo k > "$T/SBA/skills/s/api.token"; echo k > "$T/SBA/skills/s/id_dsa"; echo k > "$T/SBA/skills/s/id_ecdsa"
echo "не секрет" > "$T/SBA/skills/s/tokens/README.md"; echo "не секрет" > "$T/SBA/skills/s/secrets-howto"
run SBA now >/dev/null
check "папка secrets, *.token, id_dsa, id_ecdsa не едут, похожие имена едут" test "$(nst SBA | grep '^skills/' | LC_ALL=C sort | tr '\n' ' ')" = "skills/s/secrets-howto skills/s/tokens/README.md "
check "settings называет папку secrets" has SBA 'похоже на ключ: skills/s/secrets/key.txt' settings
# «Другой Mac» пишет ровно перед повторной сверкой: list() вызывается второй раз
mkdir -p "$T/race/cfg/agents" "$T/race/store/agents"
for f in put del both free; do echo "было $f" > "$T/race/cfg/agents/$f.md"; echo "было $f" > "$T/race/store/agents/$f.md"; done
cat > "$T/race.py" <<'EOP'
import argparse, os, sys
sys.path.insert(0, sys.argv[1])
import settings
root = sys.argv[2]
cfg, store = root + "/cfg", root + "/store"
def args():
    return argparse.Namespace(cfg=cfg, remote=store, state=root + "/state.json", work=root + "/work", trash=root + "/trash",
                              home="/h", canon="/h", mode="normal", max_delete=50, deleted_out=None, conflicts_out=None)
def put(p, text):
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)
assert settings.Sync(args(), ["agents"]).run() == 0
put(cfg + "/agents/put.md", "правка здесь")
put(cfg + "/agents/free.md", "правка без гонки")
os.unlink(cfg + "/agents/del.md")
put(store + "/agents/both.md", "раньше на другом Mac")
os.utime(store + "/agents/both.md", (1e9, 1e9))
put(cfg + "/agents/both.md", "правка здесь, новее")
real, calls = settings.Sync.list, []
def listed(self):
    calls.append(1)
    if len(calls) == 2:
        for n in ("put", "del", "both"):
            put(f"{store}/agents/{n}.md", "только что на другом Mac")
    return real(self)
settings.Sync.list = listed
assert settings.Sync(args(), ["agents"]).run() == 0
for n in ("put", "del", "both"):
    with open(f"{store}/agents/{n}.md", encoding="utf-8") as f:
        assert f.read() == "только что на другом Mac", n
with open(store + "/agents/free.md", encoding="utf-8") as f:
    assert f.read() == "правка без гонки"
with open(cfg + "/agents/put.md", encoding="utf-8") as f:
    assert f.read() == "правка здесь"
EOP
check "другой Mac успел записать: его версия не затёрта и не удалена, остальное ушло" python3 -I "$T/race.py" "$here/lib" "$T/race"

echo "== Смена хранилища: первая сверка с новым ничего не удаляет"
# Два Mac на старом хранилище; у NA есть то, чего NB и новое хранилище не видели. Первым переходит NB
N1=12121212-1111-4111-8111-111111111111   # забыта на NA, на NB ещё есть
stid() { cat "$(stf "$1" engine/storage)" 2>/dev/null; }
swset() { for m in "$@"; do mac $m; setconf $m bold; echo SETTINGS=all >> "$T/$m/config/sessync/config"; done; }
goto() { sed "s/^BUCKET=.*/BUCKET=$2/" "$T/$1/config/sessync/config" > "$T/$1.conf"; cat "$T/$1.conf" > "$T/$1/config/sessync/config"; }
nprompt() { printf '{"display":"%s","pastedContents":{},"timestamp":%s,"project":"/tmp/n","sessionId":"%s"}\n' "$2" "$3" "$4" >> "$T/$1/history.jsonl"; }
intact() {  # intact M — у M всё, что было на обоих Mac до смены
  local x=$T/$1
  for i in 1 2 3 4; do test -f "$x/projects/-tmp-n/c$i.jsonl" && test -f "$x/agents/c$i.md" || return 1; done
  grep -q "только на NA" "$x/projects/-tmp-n/onlya.jsonl" && grep -q "вложение NA" "$x/projects/-tmp-n/onlya/tool-results/t.txt" \
    && grep -q "агент NA" "$x/agents/onlya.md" && grep -q "агент NB" "$x/agents/onlyb.md" && test -f "$x/projects/-tmp-n/onlyb.jsonl" \
    && grep -q "промпт NA" "$x/history.jsonl" && grep -q "промпт NB" "$x/history.jsonl"
}
swfill() {  # swfill A B — общее на обоих, потом своё у каждого, ещё не виденное другим
  local a=$1 b=$2 i
  for i in 1 2 3 4; do say $a -tmp-n c$i "общая $i"; mkdir -p "$T/$a/agents"; echo "агент $i" > "$T/$a/agents/c$i.md"; done
  say $a -tmp-n $N1 "разовая переписка"; nprompt $a "разовый промпт" 1000 $N1
  run $a now >/dev/null; run $b now >/dev/null
  say $a -tmp-n onlya "только на NA"; mkdir -p "$T/$a/projects/-tmp-n/onlya/tool-results"; echo "вложение NA" > "$T/$a/projects/-tmp-n/onlya/tool-results/t.txt"
  echo "агент NA" > "$T/$a/agents/onlya.md"; nprompt $a "промпт NA" 2000 onlya
  run $a forget $N1 -y >/dev/null 2>&1; run $a now >/dev/null
  say $b -tmp-n onlyb "только на NB"; echo "агент NB" > "$T/$b/agents/onlyb.md"; nprompt $b "промпт NB" 3000 onlyb
}
mkdir -p "$T/s3/bold" "$T/s3/bnew"
swset NA NB; swfill NA NB
check "до смены: сессия забыта на NA, на NB ещё есть" test ! -e "$T/NA/projects/-tmp-n/$N1.jsonl" -a -e "$T/NB/projects/-tmp-n/$N1.jsonl"
check "записано, о каком хранилище состояние; ни пароля, ни адреса в нём нет" sh -c "grep -Eqx '[0-9a-f]{64}' '$(stf NA engine/storage)'"
goto NB bnew; check "NB переходит первым" run NB now
goto NA bnew
# обрыв: в новое хранилище нельзя записать, первая сверка NA не проходит
chmod -R a-w "$T/s3/bnew/v1"
check "NA: обрыв первой сверки — ошибка" not run NA now
chmod -R u+w "$T/s3/bnew/v1"
check "NA: и ничего не потеряно" test -f "$T/NA/projects/-tmp-n/onlya.jsonl" -a -f "$T/NA/agents/onlya.md" -a -f "$T/NA/projects/-tmp-n/c1.jsonl"
check "NA: повтор проходит" run NA now
check "NA: сессии, вложения, настройки и промпты на месте, чужие пришли" intact NA
run NB now >/dev/null
check "NB: получил всё от NA через новое хранилище" intact NB
check "ничего не удалялось: корзина — только забытая сессия" sh -c "$(declare -f at); T='$T' here='$here'; ! at NA 'rclone lsf -R --files-only ss:trash' | grep -v -q $N1"
check "забытая на NA сессия не вернулась" test ! -e "$T/NA/projects/-tmp-n/$N1.jsonl" -a ! -e "$T/NB/projects/-tmp-n/$N1.jsonl"
check "и её промпт тоже" sh -c "! grep -q 'разовый промпт' '$T/NA/history.jsonl' '$T/NB/history.jsonl'"
check "копий и веток смена не создала" sh -c "! find '$T/NA' '$T/NB' -name '*.conflict*' | grep -q . && test ! -s '$(stf NA forks)'"
check "дальше — ничего не гоняется" has NA 'отправлено файлов 0, получено 0' now
mac NC; setconf NC bnew; echo SETTINGS=all >> "$T/NC/config/sessync/config"; run NC now >/dev/null
check "новый Mac берёт из нового хранилища всё, и промпты" intact NC
rm "$T/NA/projects/-tmp-n/c1.jsonl" "$T/NA/agents/c1.md"; run NA now >/dev/null; run NB now >/dev/null
check "после первой сверки удаления снова синхронизируются" test ! -e "$T/NB/projects/-tmp-n/c1.jsonl" -a ! -e "$T/NB/agents/c1.md"

# Промпты Mac, который на новое хранилище не перешёл, уносит другой
mkdir -p "$T/s3/bret"; goto NC bret; run NC now >/dev/null
mac ND; setconf ND bret; run ND now >/dev/null
check "в новом хранилище и промпты Mac, который туда не перешёл" sh -c "grep -q 'промпт NA' '$T/ND/history.jsonl' && grep -q 'промпт NB' '$T/ND/history.jsonl'"

# То же хранилище опустошили: состояние больше не о нём
mkdir -p "$T/s3/bwipe"; goto NC bwipe; run NC now >/dev/null
rm -rf "$T/s3/bwipe"; mkdir -p "$T/s3/bwipe"
check "опустошённое хранилище наполняется заново" run NC now
check "и здесь ничего не удалено" test -f "$T/NC/projects/-tmp-n/onlya.jsonl" -a -f "$T/NC/agents/onlya.md"
check "в хранилище снова всё" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; nhas NC agents/onlya.md && at NC 'rclone lsf -R --files-only ss:projects' | grep -q onlya.jsonl"
# Состояние от прежней версии (без записи о хранилище), адрес тот же: удаления ходят как раньше
sleep 1; run NC now >/dev/null   # последняя сверка — позже, чем заведено хранилище
rm "$(stf NC engine/storage)" "$T/NC/agents/c2.md" "$T/NC/projects/-tmp-n/c2.jsonl"; run NC now >/dev/null
check "обновление версии — не смена хранилища" sh -c "$(declare -f at nst nhas); T='$T' here='$here'; test ! -e '$T/NC/agents/c2.md' && ! nhas NC agents/c2.md && ! at NC 'rclone lsf -R --files-only ss:projects' | grep -q c2.jsonl"
# Нельзя перенести метки забытых — на новое хранилище не переходим, запись о прежнем остаётся
mkdir -p "$T/s3/bfail"; goto NC bfail; was=$(stid NC); run NC now >/dev/null; goto NC bwipe
sid0=$(stid NC); mkdir -p "$T/s3/bfail2"; run NC now >/dev/null; sid1=$(stid NC); goto NC bfail
fdir=$(at NC "rclone cryptdecode --reverse ss: forgotten" | cut -f2 | tr -d " ")
check "запись меняется вместе с хранилищем и возвращается с ним" test "$sid0" != "$was" -a "$sid1" = "$was"
rm -f "$T/s3/bfail/v1/$fdir/"*; chmod a-w "$T/s3/bfail/v1/$fdir"
check "метки забытых не перенести: ошибка" not run NC now
check "ошибка названа" contains "$(stf NC error)" "не удалось перейти на другое хранилище"
check "запись о хранилище прежняя, состояние цело" test "$(stid NC)" = "$was" -a -f "$(stf NC engine/projects.json)"
chmod u+w "$T/s3/bfail/v1/$fdir"; run NC now >/dev/null
check "потом метка на месте" sh -c "$(declare -f at); T='$T' here='$here'; at NC 'rclone lsf ss:forgotten' | grep -qx $N1"

echo "== Смена хранилища: прежнее оно или нет, говорит его id, а не адрес"
ids() { at "$1" "rclone lsf --files-only ss:" | grep '^id-'; }
noid() { local f; f=$(stf "$1" engine/storage); sed -n 1p "$f" > "$f.1"; mv "$f.1" "$f"; }   # запись версии без id
idgone() { local i; for i in $(ids "$1"); do at "$1" "rclone deletefile ss:$i"; done; }        # хранилище версии без id
rhas() { local m=$1 i; shift; for i in "$@"; do test -f "$T/$m/projects/-tmp-r/$i.jsonl" || return 1; done; }
rnot() { test ! -e "$T/$1/projects/-tmp-r/$2.jsonl"; }
mkdir -p "$T/s3/bid"; swset RA RB; goto RA bid; goto RB bid
for i in 1 2 3 4 5 6; do say RA -tmp-r r$i "общая $i"; done
run RA now >/dev/null; run RB now >/dev/null
check "id в хранилище один, записан на обоих Mac" sh -c "test \"$(ids RA)\" = '$(sed -n 2p "$(stf RA engine/storage)")' -a '$(stid RA)' = '$(stid RB)'"
# Опустошили (целиком или только данные), другой Mac наполнил по тому же адресу; onlyr он не видел
for w in bid bid/v1; do
  say RA -tmp-r onlyr "RB этого не видел $w"; run RA now >/dev/null; was=$(stid RA)
  rm -rf "$T/s3/$w"; mkdir -p "$T/s3/$w"; rm -f "$T/RB/projects/-tmp-r/onlyr.jsonl" "$(stf RB engine/projects.json)"
  run RB now >/dev/null
  check "опустошено ($w) и наполнено другим Mac: сверка проходит" run RA now
  check "($w) ничего не удалено, id новый" sh -c "$(declare -f rhas); T='$T'; rhas RA onlyr r1 r6 && test '$(stid RA)' != '$was'"
  run RB now >/dev/null; check "($w) другой Mac получил недостающее" rhas RB onlyr
done
# Два Mac завели id одновременно: в хранилище оба, у каждого записан свой
at RA "printf 'x\n' | rclone rcat ss:id-00000000000000000000000000000000"
rm "$T/RA/projects/-tmp-r/r1.jsonl"; run RA now >/dev/null; run RB now >/dev/null
check "два id сразу — хранилище прежнее, удаление дошло" sh -c "$(declare -f rnot); T='$T'; rnot RA r1 && rnot RB r1"
# Хранилище и состояние версии без id: первый Mac заводит id, ни один не начинает состояние заново
sleep 1; run RA now >/dev/null; run RB now >/dev/null; idgone RA; noid RA; rm "$(stf RB engine/storage)"
rm "$T/RA/projects/-tmp-r/r2.jsonl"; run RA now >/dev/null
rm "$T/RB/projects/-tmp-r/r3.jsonl"; run RB now >/dev/null; run RA now >/dev/null
check "обновление по очереди: удаления с обоих Mac дошли" sh -c "$(declare -f rnot); T='$T'; for m in RA RB; do rnot \$m r2 && rnot \$m r3 || exit 1; done"
check "и id один" sh -c "test '$(ids RA | grep -c .)' = 1 -a '$(stid RA)' = '$(stid RB)'"
# id не прочитать: ошибка, а не «id нет»
was=$(stid RA); wasid=$(ids RA); chmod u-r "$T/s3/bid/v1"
check "id не прочитать: ошибка" not run RA now
check "и она названа" contains "$(stf RA error)" "id хранилища"
chmod u+r "$T/s3/bid/v1"
check "состояние и id прежние" test "$(stid RA)" = "$was" -a "$(ids RA)" = "$wasid" -a -f "$(stf RA engine/projects.json)"
rm -f "$T/RA/projects/-tmp-r/r4.jsonl"; check "id читается: сверка проходит" run RA now
check "и удаление не отменилось" rnot RA r4
# id не записать: ошибка, повтор его заводит
idgone RA; chmod u-w "$T/s3/bid/v1"
check "id не записать: ошибка" not run RA now
check "и она названа тоже" contains "$(stf RA error)" "id хранилища"
chmod u+w "$T/s3/bid/v1"; run RA now >/dev/null
check "повтор заводит id" test "$(ids RA)" = "$(sed -n 2p "$(stf RA engine/storage)")"
# Копия хранилища по другому адресу: id тот же, но в ней нет того, что пришло позже
mkdir -p "$T/s3/bid3"; cp -R "$T/s3/bid/." "$T/s3/bid3/"; say RA -tmp-r onlyr3 "позже копии"; run RA now >/dev/null
rm -rf "$T/RE"; cp -Rp "$T/RA" "$T/RE"; goto RE bid3; run RE now >/dev/null
check "копия хранилища по новому адресу: ничего не удалено" rhas RE onlyr3 onlyr r5 r6
rm "$T/RA/projects/-tmp-r/onlyr3.jsonl"; run RA now >/dev/null
# Наполнено заново ещё при версии без id: его нет ни в хранилище, ни в записи, но контрольный файл новее сверки
say RA -tmp-r onlyr2 "RB не видел"; run RA now >/dev/null; sleep 1
rm -rf "$T/s3/bid"; mkdir -p "$T/s3/bid"; run RB now >/dev/null; idgone RB; noid RA
run RA now >/dev/null; check "наполнено заново до обновления: ничего не удалено" rhas RA onlyr2 onlyr r5 r6
# Адрес сменили ещё на старой версии; новое хранилище старше последней сверки с прежним
mkdir -p "$T/s3/bid2"; swset RC; goto RC bid2; mkdir -p "$T/RC/projects/-tmp-r"
cp "$T/RA/projects/-tmp-r/"{onlyr,r5,r6}.jsonl "$T/RC/projects/-tmp-r/"; run RC now >/dev/null
sleep 1; run RA now >/dev/null; rm -rf "$T/RE"; cp -Rp "$T/RA" "$T/RE"; noid RE
rm "$(stf RA engine/storage)"; goto RA bid2
src2() { CLAUDE_CONFIG_DIR="$T/$1" XDG_CONFIG_HOME="$T/$1/config" XDG_STATE_HOME="$T/$1/state" bash -c "source '$here/bin/sessync' version >/dev/null; $2"; }
rm -rf "$T/RD"; cp -Rp "$T/RA" "$T/RD"; goto RD bid; sleep 1; run RD now >/dev/null; sleep 1; rm "$(stf RD engine/storage)"
sleep 1; check "адрес не менялся: хранилище прежнее" src2 RD 'load_env && storage_same'
mv "$(stf RD last)" "$T/RD.last"
check "ни одной целой сверки не записано: уверенности нет" not src2 RD 'load_env && places_same "$conf"'
mv "$T/RD.last" "$(stf RD last)"; goto RD bid2; src2 RD storage_note
check "setup после этого не считает новое хранилище прежним" test "$(stid RD)" = -
run RA now >/dev/null; check "адрес сменён до обновления: ничего не удалено" rhas RA onlyr2 onlyr r5 r6
goto RE bid2; at RE "rclone deletefile ss:projects/-tmp-r/onlyr2.jsonl"
run RE now >/dev/null; check "и при записи об адресе без id" rhas RE onlyr2 onlyr r5 r6
# Имя rclone то же, а ведёт в другое место
for m in XA XB; do mac $m; printf 'STORAGE=rclone\nREMOTE=al:sessync\n' > "$T/$m/config/sessync/config"; done
alias_to() { mkdir -p "$T/al/$1"; printf '[al]\ntype = alias\nremote = %s\n' "$T/al/$1" > "$RCLONE_CONFIG"; }
alias_to one; for i in 1 2 3 4; do say XA -tmp-r x$i "общая $i"; done
run XA now >/dev/null; run XB now >/dev/null
alias_to two; run XB now >/dev/null; sleep 1; alias_to one; sleep 1
say XA -tmp-r onlyx "только в первом"; run XA now >/dev/null
rm -rf "$T/XC"; cp -Rp "$T/XA" "$T/XC"; noid XC; alias_to two
run XA now >/dev/null; check "имя rclone ведёт в другое хранилище: ничего не удалено" rhas XA onlyx x1 x4
at XA "rclone deletefile ss:projects/-tmp-r/onlyx.jsonl"
run XC now >/dev/null; check "и при состоянии версии без id" rhas XC onlyx x1 x4
: > "$RCLONE_CONFIG"

echo "== Смена хранилища: возвращённая и снова забытая сессия — в корзине, забытая насовсем — нигде"
psid() { echo "12121212-1111-4111-8111-11111111111$1"; }
pf() { echo "$T/$1/projects/-tmp-r/$(psid "$2")"; }   # путь сессии без .jsonl
ptr() { at PA "rclone lsf -R --files-only ss:trash" | grep -c "/projects/-tmp-r/$(psid "$1")$2"; }   # файлов в корзине
pmark() { at PA "rclone lsf ss:forgotten" | grep -qxF "$(psid "$1")$2"; }
pgo() { mkdir -p "$T/s3/$1"; goto PA "$1"; goto PB "$1"; }
pdir() { echo "$T/s3/$1/v1/$(at PA 'rclone cryptdecode --reverse ss: trash' | awk '{print $NF}')"; }
swset PA PB; pgo pt1
for i in 1 2 3 4 5 6 7 8; do say PA -tmp-r k$i "общая $i"; done
say PA -tmp-r "$(psid 1)" "возвращённая"; say PA "-tmp-r/$(psid 1)/subagents" agent-1 "субагент"
ln -s /tmp/r/цель "$(pf PA 1)/ссылка"
printf '{"display":"вопрос возвращённой","pastedContents":{},"timestamp":%s000,"project":"/tmp/r","sessionId":"%s"}\n' "$(date +%s)" "$(psid 1)" > "$T/PA/history.jsonl"
run PA now >/dev/null; run PB now >/dev/null
SESSYNC_TEST_TODAY=$(date -v-1d +%F 2>/dev/null || date -d yesterday +%F) ss PA forget "$(psid 1)" -y >/dev/null; run PB now >/dev/null
check "обычная: второй Mac вторую копию в корзину не кладёт" test ! -e "$(pf PB 1).jsonl" -a "$(ptr 1 .jsonl)" = 1 -a "$(ptr 1 /subagents/)" = 1
run PA restore "$(psid 1)" >/dev/null; run PA now >/dev/null
check "возвращена на PA со ссылкой и субагентом" test -f "$(pf PA 1).jsonl" -a -L "$(pf PA 1)/ссылка" -a -f "$(pf PA 1)/subagents/agent-1.jsonl"
# PB этого не видел и переходит первым — со своим прежним списком забытых
pgo pt2; run PB now >/dev/null
tr=$(pdir pt2); chmod u-w "$tr"
check "в корзину не положить: ошибка" not run PA now
check "и сессия на месте" contains "$(pf PA 1).jsonl" "возвращённая"
chmod u+w "$tr"; chmod u-r "$tr"
check "корзину не прочитать: ошибка" not run PA now
check "и сессия на месте, со ссылкой" test -f "$(pf PA 1).jsonl" -a -L "$(pf PA 1)/ссылка"
chmod u+r "$tr"; check "повтор проходит" run PA now
check "забыта и здесь" test ! -e "$(pf PA 1).jsonl" -a ! -e "$(pf PA 1)"
check "PB перешёл раньше PA: копия в корзине нового хранилища, одна" test "$(ptr 1 .jsonl)" = 1 -a "$(ptr 1 /)" = 2
run PB now >/dev/null; run PA now >/dev/null
check "дальше копий не прибавляется" test "$(ptr 1 '[./]')" = 3
check "restore возвращает её и её промпт" has PA 'Её промпты вернулись в историю: 1' restore "$(psid 1)"
check "целиком" sh -c "grep -q возвращённая '$(pf PA 1).jsonl' && grep -q субагент '$(pf PA 1)/subagents/agent-1.jsonl' && test \"\$(readlink '$(pf PA 1)/ссылка')\" = /tmp/r/цель"
# Ни разу не отправленная, а корзина недоступна: остаётся здесь до следующей сверки
say PA -tmp-r "$(psid 2)" "не отправлялась"; tr=$(pdir pt2); chmod -R u-w "$tr"
check "forget не отправленной, в корзину не положить: удалит позже" has PA 'при следующей синхронизации' forget "$(psid 2)" -y
check "файл на месте" test -f "$(pf PA 2).jsonl"
chmod -R u+w "$tr"; run PA now >/dev/null
check "повтор: удалена, копия в корзине" test ! -e "$(pf PA 2).jsonl" -a "$(ptr 2 .jsonl)" = 1
# --now: метка <id>.now едет в новое хранилище, другой Mac копии не оставляет
for i in 3 4 5 6 7; do say PA -tmp-r "$(psid $i)" "насовсем $i"; done
run PA now >/dev/null; run PB now >/dev/null
ss PA forget "$(psid 3)" --now -y >/dev/null
ss PA forget "$(psid 4)" -y >/dev/null; ss PA forget "$(psid 4)" --now -y >/dev/null
check "--now: в хранилище метка и пометка «насовсем», и у забытой раньше" sh -c "$(declare -f at psid pmark); T='$T' here='$here'; for i in 3 4; do pmark \$i '' && pmark \$i .now || exit 1; done"
cp "$(pf PB 5).jsonl" "$T/p5"; ss PA forget "$(psid 5)" --now -y >/dev/null; run PB now >/dev/null
check "--now, прежнее хранилище: у PB удалена, в корзине пусто" test ! -e "$(pf PB 5).jsonl" -a "$(ptr 5 '')" = 0
for i in 3 4 5; do cp "$T/p5" "$(pf PB $i).jsonl"; done   # PB их ещё не удалил
pgo pt3; run PA now >/dev/null; run PB now >/dev/null
check "--now, новое хранилище: у PB удалены" test ! -e "$(pf PB 3).jsonl" -a ! -e "$(pf PB 4).jsonl" -a ! -e "$(pf PB 5).jsonl"
check "--now, новое хранилище: копий в корзине нет" test "$(ptr 3 '')$(ptr 4 '')$(ptr 5 '')" = 000
# Первый Mac прервался сразу после метки: файлы в хранилище доудаляет другой, тоже мимо корзины
at PA "for x in $(psid 6) $(psid 6).now; do printf x | rclone rcat ss:forgotten/\$x; done"; run PB now >/dev/null
check "--now, прерванное: доделал другой Mac, корзина пуста" sh -c "$(declare -f at psid ptr); T='$T' here='$here'; ! at PA 'rclone lsf -R ss:projects' | grep -q $(psid 6) && test \$(ptr 6 '') = 0"
# Пометка «насовсем» без метки (её не убрал restore прежней версии) к обычному forget не относится
at PA "printf x | rclone rcat ss:forgotten/$(psid 7).now"; ss PA forget "$(psid 7)" -y >/dev/null
check "обычный forget: в корзине, чужой пометки «насовсем» нет" sh -c "$(declare -f at psid ptr pmark); T='$T' here='$here'; test \$(ptr 7 .jsonl) = 1 && pmark 7 '' && ! pmark 7 .now"
at PA "printf x | rclone rcat ss:forgotten/$(psid 7).now"; run PA restore "$(psid 7)" >/dev/null
check "restore убирает обе" sh -c "$(declare -f at psid pmark); T='$T' here='$here'; ! pmark 7 '' && ! pmark 7 .now"

echo "== sessync forget: дописанное только здесь не теряется, когда в корзине копия короче"
usid() { echo "34343434-1111-4111-8111-1111111111$(printf %02d "$1")"; }
uf() { echo "$T/$1/projects/-tmp-u/$(usid "$2")"; }   # путь сессии без .jsonl
utr() { at UA "rclone lsf -R --files-only ss:trash" | grep -c "/-tmp-u/$(usid "$1")$2"; }   # файлов в корзине
ugo() { mkdir -p "$T/s3/$1"; goto UA "$1"; goto UB "$1"; goto UC "$1"; }
udir() { echo "$T/s3/$1/v1/$(at UA 'rclone cryptdecode --reverse ss: trash' | awk '{print $NF}')"; }
uhas() {  # uhas M n строка… — в переписке n на M эти строки по порядку, и других нет
  local f; f="$(uf "$1" "$2").jsonl"; shift 2
  test "$(jq -r .message.content "$f")" = "$(printf '%s\n' "$@")"
}
ago=$(date -v-1d +%F 2>/dev/null || date -d yesterday +%F)
swset UA UB UC; ugo ut1
for i in 1 2 3 4 5 6 7 8 9 10; do say UA -tmp-u k$i "общая $i"; done
for i in 1 2 3 4 5 6 7 8; do say UA -tmp-u "$(usid $i)" "первая $i"; done
mkdir -p "$(uf UA 7)/tool-results"; echo "вложение" > "$(uf UA 7)/tool-results/t.txt"
run UA now >/dev/null; run UB now >/dev/null

# То же хранилище: вернули, дописали, забыли снова до сверки (копия в корзине — вчерашняя и сегодняшняя)
SESSYNC_TEST_TODAY=$ago ss UA forget "$(usid 1)" -y >/dev/null; ss UA forget "$(usid 2)" -y >/dev/null
for i in 1 2; do run UA restore "$(usid $i)" >/dev/null; say UA -tmp-u "$(usid $i)" "дописано $i"; ss UA forget "$(usid $i)" -y >/dev/null; done
check "вернули, дописали, забыли: здесь удалены" test ! -e "$(uf UA 1).jsonl" -a ! -e "$(uf UA 2).jsonl"
check "копия вчерашняя: вся сессия и в сегодняшней папке, срок корзины — от сегодня" test "$(utr 1 '.jsonl$')" = 2
check "копия сегодняшняя: к ней только хвост" test "$(utr 2 '.jsonl$')$(utr 2 .jsonl/)" = 11
for i in 1 2; do run UA restore "$(usid $i)" >/dev/null; done
check "копия вчерашняя: restore возвращает все строки" uhas UA 1 "первая 1" "дописано 1"
check "копия сегодняшняя: restore возвращает все строки" uhas UA 2 "первая 2" "дописано 2"
check "без копий-конфликтов" test ! -e "$(uf UA 1).jsonl.conflict1" -a ! -e "$(uf UA 2).jsonl.conflict1"

# Забыта на UA, а на UB дописано и не отправлено; в конце — недописанная строка
say UB -tmp-u "$(usid 3)" "хвост UB"; printf '{"недописано' > "$T/ucut"; cat "$T/ucut" >> "$(uf UB 3).jsonl"
cp "$(uf UB 3).jsonl" "$T/u3"
ss UA forget "$(usid 3)" -y >/dev/null; tr=$(udir ut1); chmod -R u-w "$tr"
check "хвост в корзину не положить: ошибка" not run UB now
check "и файл на месте" cmp "$(uf UB 3).jsonl" "$T/u3"
chmod -R u+w "$tr"; run UB now >/dev/null
check "повтор: на втором Mac удалена" test ! -e "$(uf UB 3).jsonl"
run UB restore "$(usid 3)" >/dev/null
check "неотправленный хвост второго Mac вернулся, до последнего байта" cmp "$(uf UB 3).jsonl" "$T/u3"

# Версии разошлись: на UA дописано одно и отправлено, на UB — другое
say UA -tmp-u "$(usid 4)" "ветка UA"; run UA now >/dev/null; say UB -tmp-u "$(usid 4)" "ветка UB"
cp "$(uf UB 4).jsonl" "$T/u4"
ss UA forget "$(usid 4)" -y >/dev/null; cp "$T/u4" "$(uf UB 4).jsonl"; run UB now >/dev/null
check "разошлись: на втором Mac удалена" test ! -e "$(uf UB 4).jsonl"
cp "$T/u4" "$(uf UB 4).jsonl"; run UB now >/dev/null
check "та же ветка второй раз — копия одна" test "$(utr 4 '.jsonl.conflict')" = 1
run UA restore "$(usid 4)" >/dev/null
check "restore возвращает версию хранилища" uhas UA 4 "первая 4" "ветка UA"
check "и ветку второго Mac рядом" cmp "$(uf UA 4).jsonl.conflict1" "$T/u4"

# Вложение изменилось на втором Mac после сверки
echo "вложение, правка UB" > "$(uf UB 7)/tool-results/t.txt"
ss UA forget "$(usid 7)" -y >/dev/null; run UB now >/dev/null
check "вложение: на втором Mac удалено" test ! -e "$(uf UB 7)"
run UA restore "$(usid 7)" >/dev/null
check "вложение: обе версии вернулись" sh -c "cat '$(uf UA 7)/tool-results/'* | grep -qx 'вложение' && cat '$(uf UA 7)/tool-results/'* | grep -qx 'вложение, правка UB'"

# Копия вложения вчерашняя: более новая здешняя версия — под своим именем, более старая — рядом
d=$(uf UA 11)/tool-results; say UA -tmp-u "$(usid 11)" "первая 11"; mkdir -p "$d"; echo было > "$d/new.txt"; echo было > "$d/old.txt"
run UA now >/dev/null; run UB now >/dev/null
d=$(uf UB 11)/tool-results; echo "новее на UB" > "$d/new.txt"; echo "старее на UB" > "$d/old.txt"; touch -t 202001010000 "$d/old.txt"
SESSYNC_TEST_TODAY=$ago ss UA forget "$(usid 11)" -y >/dev/null; run UB now >/dev/null; run UA restore "$(usid 11)" >/dev/null
d=$(uf UA 11)/tool-results
check "вложение новее копии в корзине: вернулась новая версия" contains "$d/new.txt" "новее на UB"
check "вложение старее: вернулись версия хранилища и здешняя рядом" sh -c "grep -qx было '$d/old.txt' && grep -qx 'старее на UB' '$d/old.txt.conflict1'"

# --now: и длинный хвост второго Mac нигде не остаётся
say UB -tmp-u "$(usid 5)" "хвост насовсем"
SESSYNC_TEST_TODAY=$ago ss UA forget "$(usid 5)" -y >/dev/null; ss UA forget "$(usid 5)" --now -y >/dev/null
run UB now >/dev/null
check "--now: у второго Mac удалена, копий в корзине нет" test ! -e "$(uf UB 5).jsonl" -a "$(utr 5 '')" = 0

# Другое хранилище: UB помнит, что сессия забыта, у UC — короткая копия, UA её вернул и дописал.
# Переходят UB, UC, UA
for m in UA UB UC; do run $m now >/dev/null; done
ss UA forget "$(usid 6)" -y >/dev/null; run UB now >/dev/null
run UA restore "$(usid 6)" >/dev/null; run UA now >/dev/null; say UA -tmp-u "$(usid 6)" "дописано 6"
ugo ut2; run UB now >/dev/null; run UC now >/dev/null
check "новое хранилище: короткая копия UC уже в корзине" test ! -e "$(uf UC 6).jsonl" -a "$(utr 6 .jsonl)" = 1
run UA now >/dev/null
check "новое хранилище: удалена и здесь" test ! -e "$(uf UA 6).jsonl"
run UA now >/dev/null; run UB now >/dev/null
run UA restore "$(usid 6)" >/dev/null
check "новое хранилище: restore возвращает все строки" uhas UA 6 "первая 6" "дописано 6"

# Синхронизация выключена: чего нет в хранилище целиком, остаётся до сверки
run UA now >/dev/null; say UA -tmp-u "$(usid 8)" "дописано 8"; run UA off >/dev/null
say UA -tmp-u "$(usid 9)" "не отправлялась 9"; say UA -tmp-u "$(usid 10)" "насовсем 10"
check "выключено, дописано после сверки: остаётся здесь" has UA 'остаётся здесь до следующей синхронизации' forget "$(usid 8)" -y
check "выключено, не отправлялась: остаётся здесь" has UA 'остаётся здесь до следующей синхронизации' forget "$(usid 9)" -y
check "файлы на месте" sh -c "grep -q 'дописано 8' '$(uf UA 8).jsonl' && grep -q 'не отправлялась 9' '$(uf UA 9).jsonl'"
ss UA _forget_closed "$(usid 9)"
check "выключено, хук конца: тоже остаётся" test -f "$(uf UA 9).jsonl"
touch "$(stf UA forget/$(usid 7))"; ss UA _forget_closed "$(usid 7)"
check "выключено, хук конца, отправленная целиком: удалена" test ! -e "$(uf UA 7).jsonl"
printf '{"display":"вопрос насовсем","pastedContents":{},"timestamp":1000,"project":"/tmp/u","sessionId":"%s"}\n' "$(usid 4)" >> "$T/UA/history.jsonl"
echo now > "$(stf UA forget/$(usid 4))"; ss UA _forget_closed "$(usid 4)"
check "выключено, хук конца, --now: удалена, промпты не сохранены" test ! -e "$(uf UA 4).jsonl" -a ! -e "$(stf UA forgot-prompts/$(usid 4).jsonl)"
check "выключено, --now: удалена сразу" has UA 'Удалена на этом Mac' forget "$(usid 10)" --now -y
check "и файла нет" test ! -e "$(uf UA 10).jsonl"
run UA on >/dev/null; run UA now >/dev/null
check "включили: удалены" test ! -e "$(uf UA 8).jsonl" -a ! -e "$(uf UA 9).jsonl"
check "насовсем — без копии" test "$(utr 10 '')" = 0
for i in 8 9; do run UA restore "$(usid $i)" >/dev/null; done
check "и restore возвращает их целиком" sh -c "$(declare -f uhas uf usid); T='$T'; uhas UA 8 'первая 8' 'дописано 8' && uhas UA 9 'не отправлялась 9'"

# Синхронизация не удалась (хранилище только для чтения): дописанное остаётся, отправленное удаляется
run UA now >/dev/null; say UA -tmp-u "$(usid 9)" "дописано 9"; chmod -R u-w "$T/s3/ut2"
check "сбой сверки, дописанное: удалю при следующей" has UA 'при следующей синхронизации' forget "$(usid 9)" -y
check "и файл на месте" contains "$(uf UA 9).jsonl" "дописано 9"
check "сбой сверки, отправленная целиком: удалена" has UA 'Удалена на этом Mac' forget "$(usid 8)" -y
chmod -R u+w "$T/s3/ut2"; run UA now >/dev/null; run UA restore "$(usid 9)" >/dev/null
check "повтор и restore: все строки" uhas UA 9 "не отправлялась 9" "дописано 9"

echo "== sessync forget: дописанное во время самого удаления"
# rclone и python3 — подставные: выполняют настоящую команду, а строку в переписку дописывают после вызова
# rclone (файл at) или перед вызовом движка (файл py), подходящего под образец
w=$T/late; mkdir -p "$w/src/bin"; ln -s "$here/lib" "$w/src/lib"
sed "s|^export PATH=\"|&$w:|" "$here/bin/sessync" > "$w/src/bin/sessync"; chmod +x "$w/src/bin/sessync"
cat > "$w/rclone" <<W
#!/bin/bash
"$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v rclone)" "\$@"; r=\$?
if [ -s "$w/at" ] && [ -f "\$(cat "$w/file")" ] && printf '%s' "\$*" | grep -qE "\$(cat "$w/at")"; then cat "$w/line" >> "\$(cat "$w/file")"; echo 1 >> "$w/n"; fi
exit \$r
W
cat > "$w/python3" <<W
#!/bin/bash
if [ -s "$w/py" ] && printf '%s' "\$*" | grep -qE "\$(cat "$w/py")"; then : > "$w/py"; cat "$w/line" >> "\$(cat "$w/file")"; echo 1 >> "$w/n"; fi
exec "$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v "${SESSYNC_PYTHON:-python3}")" "\$@"
W
chmod +x "$w/rclone" "$w/python3"
late() {  # late at|py ОБРАЗЕЦ n команда… — VA выполняет команду, а в сессию n в этот миг дописывают строку
  local what=$1 pat=$2 n=$3; shift 3
  : > "$w/at"; : > "$w/py"; : > "$w/n"; uf VA "$n" | sed 's/$/.jsonl/' | tr -d '\n' > "$w/file"
  printf '{"type":"user","message":{"role":"user","content":"в последний миг %s"},"sessionId":"%s"}\n' "$n" "$(usid "$n")" > "$w/line"
  printf '%s' "$pat" > "$w/$what"
  (here=$w/src; export SESSYNC_PYTHON="$w/python3"; ss VA "$@"); local r=$?
  : > "$w/at"; : > "$w/py"; return $r
}
back() { run VA now && test ! -e "$(uf VA "$1").jsonl" && run VA restore "$(usid "$1")"; }   # повтор удалил, restore вернул
vtr() { at VA "rclone lsf -R --files-only ss:trash" | grep -c "$(usid "$1")"; }
vprompt() { printf '{"display":"%s","pastedContents":{},"timestamp":1000,"project":"/tmp/u","sessionId":"%s"}\n' "$2" "$(usid "$1")" >> "$T/VA/history.jsonl"; }
kept() { stf VA "forgot-prompts/$(usid "$1").jsonl"; }
swset VA VB; mkdir -p "$T/s3/ut3"; goto VA ut3; goto VB ut3
for i in 1 2 3 4 5 6 7 8 9 10; do say VA -tmp-u k$i "общая $i"; done
for i in 21 22 23 24 25 26 27 28 29; do say VA -tmp-u "$(usid $i)" "первая $i"; done
mkdir -p "$(uf VA 29)/d"; ln -s /цель/общая "$(uf VA 29)/d/l"; ln -s /цель/та-же "$(uf VA 29)/d/m"
run VA now >/dev/null; run VB now >/dev/null

say VA -tmp-u "$(usid 21)" "дописано 21"
late at '^copy .*/forget ss:trash' 21 forget "$(usid 21)" -y >/dev/null; r=$?
check "строка во время копии хвоста в корзину: код не 0" test $r -ne 0
check "и файл на месте, со строкой" uhas VA 21 "первая 21" "дописано 21" "в последний миг 21"
check "причина в журнале" has VA 'изменился, пока сессию удаляли' log
check "повтор и restore: все строки" back 21
check "и ни одной лишней" uhas VA 21 "первая 21" "дописано 21" "в последний миг 21"
late at 'ss:trash' 22 forget "$(usid 22)" -y >/dev/null; r=$?
check "сессия в хранилище целиком, строка во время переноса в корзину: код не 0" test $r -ne 0
check "и файл на месте" contains "$(uf VA 22).jsonl" "в последний миг 22"
cp "$(uf VA 22).jsonl" "$T/v22"
check "повтор и restore — тот же файл" back 22
check "до последнего байта" cmp "$(uf VA 22).jsonl" "$T/v22"
touch "$(stf VA forget/$(usid 23))"
late py 'forget-local' 23 now >/dev/null; r=$?
check "строка между движком и удалением остального: дописали, код не 0" test $r -ne 0 -a -s "$w/n"
check "и файл на месте" contains "$(uf VA 23).jsonl" "в последний миг 23"
check "метка на месте: следующая синхронизация повторит" test -f "$(stf VA forget/$(usid 23))"
check "повтор и restore" back 23
check "первая строка и последняя вернулись" sh -c "cat '$(uf VA 23)'.jsonl* | grep -q 'первая 23' && cat '$(uf VA 23)'.jsonl* | grep -q 'в последний миг 23'"

# Синхронизация выключена или не удалась: строка между вопросом к хранилищу и удалением
vprompt 25 "вопрос 25"; run VA now >/dev/null; run VA off >/dev/null
late py 'forget-local' 24 forget "$(usid 24)" -y > "$T/v24"; r=$?
check "выключено, строка после сверки с хранилищем: код не 0" test $r -ne 0 -a -s "$w/n"
check "сказано, что остаётся здесь" contains "$T/v24" "остаётся здесь до следующей синхронизации"
check "и файл на месте" uhas VA 24 "первая 24" "в последний миг 24"
touch "$(stf VA forget/$(usid 26))"; late py 'forget-local' 26 _forget_closed "$(usid 26)"
check "выключено, хук конца: файл на месте" uhas VA 26 "первая 26" "в последний миг 26"
late py 'forget-local' 27 forget "$(usid 27)" --now -y >/dev/null; r=$?
check "выключено, --now: копия не нужна, удалена сразу" test $r -eq 0 -a -s "$w/n" -a ! -e "$(uf VA 27).jsonl"

# Забыли при выключенной синхронизации, потом — насовсем: промптов здесь не остаётся
ss VA forget "$(usid 25)" -y >/dev/null
check "выключено: промпты ждут корзины" contains "$(kept 25)" "вопрос 25"
ss VA forget "$(usid 25)" --now -y >/dev/null
check "потом --now: промптов на этом Mac нет" test ! -e "$(kept 25)"
cp "$T/VA/projects/-tmp-u/k1.jsonl" "$(kept 25)"; echo now > "$(stf VA forget/$(usid 25))"; ss VA _forget_closed "$(usid 25)"
check "хук конца, --now: тоже нет" test ! -e "$(kept 25)"
cp "$T/VA/projects/-tmp-u/k1.jsonl" "$(kept 25)"   # осталось от прежней версии
vprompt 28 "вопрос 28"; ss VA forget "$(usid 28)" -y >/dev/null; ss VB forget "$(usid 28)" --now -y >/dev/null
check "28: промпты ждут корзины, а на другом Mac просили насовсем" test -s "$(kept 28)"
run VA on >/dev/null; run VA now >/dev/null
check "включили: промптов нет" test ! -e "$(kept 25)" -a ! -e "$(kept 28)"
check "ни здесь, ни в корзине" test "$(vtr 25)$(vtr 28)" = 00
for i in 24 26; do run VA restore "$(usid $i)" >/dev/null; done
check "включили и restore: все строки" uhas VA 24 "первая 24" "в последний миг 24"
check "и после хука конца" uhas VA 26 "первая 26" "в последний миг 26"

run VA now >/dev/null; say VA -tmp-u "$(usid 26)" "дописано 26"; run VA now >/dev/null; chmod -R u-w "$T/s3/ut3"
late py 'forget-local' 26 forget "$(usid 26)" -y > "$T/v26"; r=$?
check "сбой сверки, строка после вопроса к хранилищу: код не 0" test $r -ne 0 -a -s "$w/n"
check "сказано, что при следующей" contains "$T/v26" "при следующей синхронизации"
check "и файл на месте" contains "$(uf VA 26).jsonl" "в последний миг 26"
chmod -R u+w "$T/s3/ut3"

# Ссылка: на втором Mac она ведёт в другое место
run VA now >/dev/null; run VB now >/dev/null
rm "$(uf VB 29)/d/l"; ln -s /цель/другая "$(uf VB 29)/d/l"
ss VA forget "$(usid 29)" -y >/dev/null; run VB now >/dev/null
check "ссылка: на втором Mac удалена" test ! -e "$(uf VB 29)"
run VA restore "$(usid 29)" >/dev/null
check "ссылка: вернулась версия хранилища" test "$(readlink "$(uf VA 29)/d/l")" = /цель/общая
check "и ссылка второго Mac рядом — тоже ссылкой" test "$(readlink "$(uf VA 29)/d/l.conflict1")" = /цель/другая
check "у той же ссылки копии нет" test ! -L "$(uf VA 29)/d/m.conflict1"

echo "== Мелочи"
src() { CLAUDE_CONFIG_DIR="$T/A" XDG_CONFIG_HOME="$T/A/config" XDG_STATE_HOME="$T/A/state" bash -c "source '$here/bin/sessync' version >/dev/null; $1"; }
hostid_ok() { env -u SESSYNC_HOST bash -c "source '$here/bin/sessync' version >/dev/null; host_id" | grep -Eq -- '-[0-9A-F]{8}$'; }
check "файл истории Mac: имя + начало аппаратного UUID (имена Mac совпадают)" hostid_ok
hostid_path() { env -u SESSYNC_HOST PATH=/usr/bin:/bin /bin/bash -c "source '$here/bin/sessync' version >/dev/null; host_id" | grep -Eq -- '-[0-9A-F]{8}$'; }
check "то же имя и без /usr/sbin в PATH (так запускаются хуки)" hostid_path
mkdir -p "$T/dotfiles" "$T/H/projects"; setconf H bucket
printf '{"cleanupPeriodDays": 30}\n' > "$T/dotfiles/settings.json"; chmod 644 "$T/dotfiles/settings.json"
ln -s "$T/dotfiles/settings.json" "$T/H/settings.json"
run H now >/dev/null
check "срок хранения: settings.json-ссылка осталась ссылкой" test -L "$T/H/settings.json"
check "срок хранения: записан в файл по ссылке, права прежние" sh -c "jq -e '.cleanupPeriodDays == 36500' '$T/dotfiles/settings.json' && test \"\$(stat -f %Lp '$T/dotfiles/settings.json')\" = 644"
pb="sessync-test-$$"
pbread() { osascript -l JavaScript -e "ObjC.import('AppKit'); var pb = \$.NSPasteboard.pasteboardWithName('$pb'); JSON.stringify([ObjC.deepUnwrap(pb.types), ObjC.unwrap(pb.stringForType('public.utf8-plain-text'))])"; }
printf 'секрет "в кавычках"' | SESSYNC_TEST_PASTEBOARD="$pb" src clip
out=$(pbread)
marked() { grep -q ConcealedType <<<"$out" && grep -q TransientType <<<"$out"; }
check "export: значение в буфере как есть" grep -qF 'секрет \"в кавычках\"' <<<"$out"
check "export: пометки «скрытое» и «временное» для истории буфера" marked
printf '' | SESSYNC_TEST_PASTEBOARD="$pb" src clip
out=$(pbread)
check "export: пустой ввод очищает буфер" sh -c "! grep -q секрет" <<<"$out"
osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSPasteboard.pasteboardWithName('$pb').releaseGlobally" >/dev/null 2>&1

echo "== sessync setup: хранилище, ключи и пароль — в терминале, как у человека"
PYT=${SESSYNC_PYTHON:-python3}
sm() {  # sm M command… — sessync on "Mac" M: secrets in its folder instead of the Keychain
  local m=$1; shift
  env -u SESSYNC_TEST_S3_ACCESS_KEY -u SESSYNC_TEST_S3_SECRET_KEY -u SESSYNC_TEST_PASSPHRASE \
    SESSYNC_TEST_KEYCHAIN="$T/$m/keychain" SESSYNC_BIN="$here/bin/sessync" \
    CLAUDE_CONFIG_DIR="$T/$m" XDG_CONFIG_HOME="$T/$m/config" XDG_STATE_HOME="$T/$m/state" \
    XDG_CACHE_HOME="$T/$m/cache" SESSYNC_HOST="host$m" "$here/bin/sessync" "$@"
}
tsm() {  # tsm M "command" action… — the same in a terminal (tests/tty.py); what it printed — in $T/M.out
  local m=$1 a=$2; shift 2
  "$PYT" -I "$here/tests/tty.py" "$@" -- bash -c "$(declare -f sm); T='$T' here='$here'; sm $m $a" > "$T/$m.out" 2>&1
}
smhas() { local m=$1 pat=$2; shift 2; sm "$m" "$@" 2>&1 | grep -q -- "$pat"; }
conf() { grep -qx -- "$2" "$T/$1/config/sessync/config"; }       # conf M LINE — a line of M's config
kc() { cat "$T/$1/keychain/$2" 2>/dev/null; }                     # kc M name — M's saved secret
shown() { grep -qF -- "$2" "$T/$1.out"; }                         # shown M text — it was on screen

check "без терминала: отказ" not sm M1 setup </dev/null
check "без терминала: просит свой терминал" smhas M1 'в своём терминале' setup </dev/null
mkdir -p "$T/s3/b-r2" "$T/M1/projects"   # бакет пользователь создаёт сам
check "первый Mac: Cloudflare R2, новый пароль, hook'и" tsm M1 setup \
  --expect 'Выбор [1-5]:' --send 1 --expect 'ID аккаунта Cloudflare' --send acc123 \
  --expect 'Имя бакета:' --send b-r2 \
  --expect 'S3 Access Key:' --secret AKR2TEST --expect 'S3 Secret Key:' --secret SKR2TEST-secret \
  --expect 'Enter — создать новый' --secret '' --expect '[Y/n]' --send '' \
  --expect 'не синхронизируются' --expect 'Выбор [1-3]' --send '' --expect 'Первая синхронизация'
check "setup, Enter: выбор настроек не записан" sh -c "! grep -q '^SETTINGS=' '$T/M1/config/sessync/config'"
check "R2: адрес по ID аккаунта" conf M1 'ENDPOINT=https://acc123.r2.cloudflarestorage.com'
check "R2: провайдер, регион, бакет, язык" sh -c "$(declare -f conf); T='$T'; conf M1 PROVIDER=Cloudflare && conf M1 REGION=auto && conf M1 BUCKET=b-r2 && conf M1 STORAGE=s3 && conf M1 LANGUAGE=ru"
check "R2: подсказка, где взять ключи" shown M1 'Manage API tokens'
check "ключи сохранены" test "$(kc M1 s3-access-key)" = AKR2TEST -a "$(kc M1 s3-secret-key)" = SKR2TEST-secret
check "создан пароль: 32 буквы и цифры" grep -Eqx '[A-Za-z0-9]{32}' "$T/M1/keychain/passphrase"
check "ключи и пароль не попали на экран" sh -c "! grep -qF -e AKR2TEST -e SKR2TEST -e '$(kc M1 passphrase)' '$T/M1.out'"
check "проверка доступа и пароля прошла" shown M1 'Готово: доступ к хранилищу есть'
check "hook'и добавлены" jq -e '[.hooks.SessionStart[].hooks[].command] | any(test("sessync hook start"))' "$T/M1/settings.json"
say M1 -tmp-st st1 "сессия после setup"
check "после setup синхронизация работает" sm M1 now

mkdir -p "$T/M2/projects"; printf '{"cleanupPeriodDays": 36500}\n' > "$T/M2/settings.json"
check "второй Mac с другим паролем: проверка не проходит" not tsm M2 setup \
  --expect 'Выбор [1-5]:' --send 1 --expect 'ID аккаунта' --send acc123 --expect 'Имя бакета:' --send b-r2 \
  --expect 'S3 Access Key:' --secret AKR2TEST --expect 'S3 Secret Key:' --secret SKR2TEST-secret \
  --expect 'Enter — создать новый' --secret wrong-password-12345 --expect 'Проверка не прошла'
check "второй Mac: причина — пароль не тот" shown M2 'пароль шифрования не тот'
check "второй Mac: повторный setup — без выбора хранилища, ключи остаются, пароль заменяется" tsm M2 setup \
  --expect 'S3 Access Key уже есть' --secret '' --expect 'S3 Secret Key уже есть' --secret '' \
  --expect 'Пароль шифрования уже есть' --secret "$(kc M1 passphrase)" --expect 'Готово:' \
  --expect '[Y/n]' --send n \
  --expect 'Выбор [1-3]' --send 2 --expect 'синхронизируются — all' --expect 'Первая синхронизация'
check "второй Mac: меню хранилища не показывалось" not shown M2 'Выбор [1-5]'
check "второй Mac: ключи прежние" test "$(kc M2 s3-access-key)" = AKR2TEST
check "второй Mac: от hook'ов отказались — их нет" not jq -e '.hooks' "$T/M2/settings.json"
check "второй Mac: сессии первого пришли" sh -c "$(declare -f sm); T='$T' here='$here'; sm M2 now && test -f '$T/M2/projects/-tmp-st/st1.jsonl'"
check "setup, 2: настройки — все" conf M2 SETTINGS=all
mkdir -p "$T/M2/.git"
check "повторный setup: ~/.claude в git — предупреждение, 1 выключает" tsm M2 setup \
  --expect 'S3 Access Key уже есть' --secret '' --expect 'S3 Secret Key уже есть' --secret '' \
  --expect 'Пароль шифрования уже есть' --secret '' --expect '[Y/n]' --send n \
  --expect 'синхронизируются — all' --expect 'уже лежат в git' --expect 'Выбор [1-3]' --send 1 --expect 'не синхронизируются' --expect 'Первая синхронизация'
check "setup, 1: не возить" conf M2 SETTINGS=off
check "без git предупреждения нет" not shown M1 'уже лежат в git'
check "sessync settings тоже предупреждает о git" smhas M2 'уже лежат в git' settings all
check "setup --storage, неверный выбор: хранилище не изменено" not tsm M1 'setup --storage' \
  --expect 'Выбор [1-5]:' --send 9 --expect 'не изменено'
check "и настройки прежние" conf M1 BUCKET=b-r2

mkdir -p "$T/s3/b-b2" "$T/M3/projects"
check "короткий пароль: отказ" not tsm M3 setup \
  --expect 'Выбор [1-5]:' --send 2 --expect 'Регион B2' --send us-west-004 --expect 'Имя бакета:' --send b-b2 \
  --expect 'S3 Access Key:' --secret K --expect 'S3 Secret Key:' --secret S \
  --expect 'Enter — создать новый' --secret short --expect 'Слишком короткий'
check "короткий пароль не сохранён" test ! -e "$T/M3/keychain/passphrase"
check "B2: адрес по региону" conf M3 'ENDPOINT=https://s3.us-west-004.backblazeb2.com'
check "B2: регион" conf M3 REGION=us-west-004
check "B2: подсказка про Application Keys" shown M3 'Application Keys'

mkdir -p "$T/s3/b-aws" "$T/M4/projects"
check "Amazon S3" tsm M4 setup \
  --expect 'Выбор [1-5]:' --send 3 --expect 'Регион AWS' --send eu-central-1 --expect 'Имя бакета:' --send b-aws \
  --expect 'S3 Access Key:' --secret AKAWS --expect 'S3 Secret Key:' --secret SKAWS \
  --expect 'Enter — создать новый' --secret aws-password-123456 --expect '[Y/n]' --send n \
  --expect 'Выбор [1-3]' --send 3 --expect 'Какие, через пробел' --send 'skills CLAUDE.md' --expect 'синхронизируются — CLAUDE.md,skills' --expect 'Первая синхронизация'
check "AWS: без адреса, с регионом" sh -c "$(declare -f conf); T='$T'; conf M4 ENDPOINT= && conf M4 REGION=eu-central-1 && conf M4 PROVIDER=AWS"
check "setup, 3: настройки — выбранные части" conf M4 SETTINGS=CLAUDE.md,skills
check "AWS: подсказка про IAM" shown M4 IAM
check "AWS: status называет регион" smhas M4 'b-aws (AWS eu-central-1)' status

mkdir -p "$T/s3/b-other" "$T/M5/config/sessync"
printf 'TRASH_DAYS=7\nINTERVAL=300\n' > "$T/M5/config/sessync/config"
check "другое S3-хранилище, регион пустой" tsm M5 setup \
  --expect 'Выбор [1-5]:' --send 4 --expect 'Адрес (endpoint' --send https://s3.example.net \
  --expect 'Регион (Enter' --send '' --expect 'Имя бакета:' --send b-other \
  --expect 'S3 Access Key:' --secret AKO --expect 'S3 Secret Key:' --secret SKO \
  --expect 'Enter — создать новый' --secret '' --expect '[Y/n]' --send n \
  --expect 'Выбор [1-3]' --send 9 --expect 'выбор не изменён' --expect 'Первая синхронизация'
check "другое S3: адрес и пустой регион" sh -c "$(declare -f conf); T='$T'; conf M5 ENDPOINT=https://s3.example.net && conf M5 REGION= && conf M5 PROVIDER=Other"
check "другое S3: подсказка про ключ только к бакету" shown M5 'не ключ всего аккаунта'
check "setup, неверный выбор: настройки не изменены" sh -c "! grep -q '^SETTINGS=' '$T/M5/config/sessync/config'"
check "прочие строки настроек остались" sh -c "$(declare -f conf); T='$T'; conf M5 TRASH_DAYS=7 && conf M5 INTERVAL=300"

mkdir -p "$T/M6/projects"
check "rclone: без двоеточия — отказ" not tsm M6 setup \
  --expect 'Выбор [1-5]:' --send 5 --expect 'Хранилище и папка' --send gdrive --expect 'не изменено'
check "rclone: хранилище с папкой" tsm M6 setup \
  --expect 'Выбор [1-5]:' --send 5 --expect 'Хранилище и папка' --send ":local:$T/rc-setup/sessync" \
  --expect 'Enter — создать новый' --secret '' --expect '[Y/n]' --send n \
  --expect 'Выбор [1-3]' --send 3 --expect 'Какие, через пробел' --send 'skils' --expect 'нет такой части настроек: skils' --expect 'выбор не изменён' --expect 'Первая синхронизация'
check "rclone: настройки" sh -c "$(declare -f conf); T='$T'; conf M6 STORAGE=rclone && conf M6 'REMOTE=:local:$T/rc-setup/sessync' && conf M6 BUCKET="
check "rclone: ключи S3 не спрашивались" not shown M6 'S3 Access Key'
check "rclone: папка создана, контрольный файл записан" test -d "$T/rc-setup/sessync/v1-check"
say M6 -tmp-st r1 "через rclone после setup"
check "rclone: синхронизация работает" sm M6 now

echo "== setup --storage и новые ключи или пароль: другое хранилище — объединение, то же — как было"
swsm() { for m in "$@"; do swset $m; mkdir -p "$T/$m/keychain"; echo KEY1 > "$T/$m/keychain/s3-access-key"; echo SEC1 > "$T/$m/keychain/s3-secret-key"; echo first-password-1234 > "$T/$m/keychain/passphrase"; done; }
swsetup() {  # swsetup M bucket access-key password — setup --storage целиком; пустое — оставить
  tsm "$1" 'setup --storage' --expect 'Выбор [1-5]:' --send 4 --expect 'Адрес (endpoint' --send "${5:-https://s3.example.net}" \
    --expect 'Регион (Enter' --send '' --expect 'Имя бакета:' --send "$2" \
    --expect 'S3 Access Key уже есть' --secret "$3" --expect 'S3 Secret Key уже есть' --secret '' \
    --expect 'Пароль шифрования уже есть' --secret "$4" --expect 'Готово:' --expect '[Y/n]' --send n \
    --expect 'Выбор [1-3]' --send '' --expect 'Первая синхронизация'
}
mkdir -p "$T/s3/bs1" "$T/s3/bs2"; swsm PA PB
for m in PA PB; do printf 'BUCKET=bs1\nENDPOINT=https://s3.example.net\nPROVIDER=Other\nSETTINGS=all\n' > "$T/$m/config/sessync/config"; done
mkdir -p "$T/PA/agents"; for i in 1 2 3 4; do say PA -tmp-w w$i "общая $i"; echo "$i" > "$T/PA/agents/w$i.md"; done
sm PA now >/dev/null; sm PB now >/dev/null
gone() { test ! -e "$T/$1/projects/-tmp-w/$2.jsonl" -a ! -e "$T/$1/agents/$2.md"; }
kept() { test -f "$T/$1/projects/-tmp-w/$2.jsonl" -a -f "$T/$1/agents/$2.md"; }
psw() { sm "$1" now >/dev/null; }
was=$(stid PA)
check "то же хранилище (адрес с / на конце), новые ключи: setup проходит" swsetup PA bs1 KEY2 '' https://s3.example.net/
rm "$T/PA/projects/-tmp-w/w1.jsonl" "$T/PA/agents/w1.md"; psw PA; psw PB
check "ключи сменились — запись та же, удаление дошло до другого Mac, а не отменилось" sh -c "$(declare -f gone); T='$T'; test '$(stid PA)' = '$was' && gone PA w1 && gone PB w1"
say PA -tmp-w onlya "только здесь"; echo 5 > "$T/PA/agents/onlya.md"; sm PA now >/dev/null
# состояние прежней версии: setup сам записывает, о каком хранилище оно было
rm "$(stf PA engine/storage)" "$(stf PB engine/storage)"
check "PB: setup --storage на новый бакет" swsetup PB bs2 '' ''
psw PB
check "PA: setup --storage на новый бакет" swsetup PA bs2 '' ''
check "PA: первая сверка проходит" sm PA now
check "PA: своё не удалено" kept PA onlya
psw PB
check "PB: получил его" kept PB onlya
# новый пароль: хранилище заведено заново по тому же адресу, PB наполнил его первым
rm -rf "$T/s3/bs2"; mkdir -p "$T/s3/bs2"; say PA -tmp-w neva "ещё не видел PB"; echo 6 > "$T/PA/agents/neva.md"
check "PB: новый пароль" swsetup PB bs2 '' second-password-5678
rm "$T/PB/projects/-tmp-w/w2.jsonl" "$T/PB/agents/w2.md"; psw PB
check "PA: новый пароль" swsetup PA bs2 '' second-password-5678
check "PA: сверка проходит" sm PA now
check "тот же адрес с новым паролем: ничего не удалено" sh -c "$(declare -f kept); T='$T'; kept PA w2 && kept PA neva && kept PA onlya"
psw PB
check "PB: получил то, чего у него не было" sh -c "$(declare -f kept); T='$T'; kept PB w2 && kept PB neva"
check "пароль на экран не попал" sh -c "! grep -qF second-password '$T/PA.out' '$T/PB.out' && ! grep -rqF second-password '$T/PA/state' '$T/PB/state'"

echo "== sessync export: ключи и пароль по одному через буфер обмена (тестовый, не общий)"
pbx="sessync-test-export-$$"
cat > "$T/pbget" <<'EOF'
#!/bin/sh
exec osascript -l JavaScript -e 'function run(a) { ObjC.import("AppKit"); return ObjC.unwrap($.NSPasteboard.pasteboardWithName(a[0]).stringForType("public.utf8-plain-text")) || "" }' "$1"
EOF
chmod +x "$T/pbget"
check "без терминала: отказ" not sm M1 export </dev/null
mkdir -p "$T/M7"
check "не настроено: отказ с подсказкой" not tsm M7 export --expect 'сначала sessync setup'
export SESSYNC_TEST_PASTEBOARD=$pbx
check "R2: четыре шага" tsm M1 export \
  --expect 'Шаг 1 из 4' --expect 'нажмите Enter.' --send '' \
  --expect 'Шаг 2 из 4' --expect 'нажмите Enter.' --run "'$T/pbget' $pbx > '$T/clip2'" --send '' \
  --expect 'Шаг 3 из 4' --expect 'нажмите Enter.' --run "'$T/pbget' $pbx > '$T/clip3'" --send '' \
  --expect 'Шаг 4 из 4' --expect 'очистится.' --run "'$T/pbget' $pbx > '$T/clip4'" --send '' \
  --expect 'буфер обмена очищен'
check "шаг 1: адрес хранилища для «Паролей»" shown M1 'Веб-сайт» напишите адрес хранилища: acc123.r2.cloudflarestorage.com'
check "шаг 2: в буфере — Access Key" test "$(cat "$T/clip2")" = AKR2TEST
check "шаг 3: в буфере — пароль шифрования" test "$(cat "$T/clip3")" = "$(kc M1 passphrase)"
check "шаг 4: Secret Key и настройки для заметок" sh -c "grep -qx 'S3 Secret Key: SKR2TEST-secret' '$T/clip4' && grep -qx 'BUCKET=b-r2' '$T/clip4' && grep -qx 'ENDPOINT=https://acc123.r2.cloudflarestorage.com' '$T/clip4'"
check "в конце буфер пуст" test -z "$("$T/pbget" "$pbx")"
check "на экран ничего секретного" sh -c "! grep -qF -e AKR2TEST -e SKR2TEST -e '$(kc M1 passphrase)' '$T/M1.out'"
check "rclone: без ключей S3" tsm M6 export \
  --expect 'Шаг 1 из 4' --send '' --expect 'Впишите sessync' --send '' \
  --expect 'Шаг 3 из 4' --expect 'нажмите Enter.' --run "'$T/pbget' $pbx > '$T/clip3'" --send '' \
  --expect 'Шаг 4 из 4' --expect 'очистится.' --run "'$T/pbget' $pbx > '$T/clip4'" --send '' \
  --expect 'буфер обмена очищен'
check "rclone: адрес для «Паролей» — rclone.org" shown M6 'адрес хранилища: rclone.org'
check "rclone: шаг 3 — пароль" test "$(cat "$T/clip3")" = "$(kc M6 passphrase)"
check "rclone: шаг 4 — настройки, без Secret Key" sh -c "grep -qx 'REMOTE=:local:$T/rc-setup/sessync' '$T/clip4' && ! grep -q 'Secret Key' '$T/clip4'"
check "AWS: адрес для «Паролей» — s3.amazonaws.com" tsm M4 export \
  --expect 'адрес хранилища: s3.amazonaws.com' --send '' --expect 'Шаг 2 из 4' --send '' \
  --expect 'Шаг 3 из 4' --send '' --expect 'Шаг 4 из 4' --send '' --expect 'буфер обмена очищен'
unset SESSYNC_TEST_PASTEBOARD
osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSPasteboard.pasteboardWithName('$pbx').releaseGlobally" >/dev/null 2>&1

echo "== Поиск"
check "find находит по переписке" sh -c "$(declare -f ss); T='$T' here='$here'; ss B find уникальнаяфраза | grep -q 'claude -r s5'"
check "find: несуществующее не находит" has B 'Ничего не найдено' find нетакогослова
# В транскрипт может попасть вывод команд или текст страницы с ESC-последовательностями
say A -tmp-p1 s6 'опасныйтекст \u001b]0;pwned\u0007 \u001b[31mкрасный‮ конец'
out=$(ss A find опасныйтекст)
check "find находит сессию с управляющими символами" grep -q 'claude -r s6' <<<"$out"
check "find не выводит ESC, BEL и bidi" sh -c "! printf '%s' \"\$1\" | LC_ALL=C grep -q \$'[\\x1b\\x07]\\|\\xe2\\x80\\xae'" _ "$out"

echo "== Поиск: маска похожего на ключи"
# Значения собраны из частей: в исходнике нет цельных строк, похожих на настоящие ключи. sk-, ghp_ и github_pat_
# — только строчные буквы: правило длинных base64 их не поймает, и тест проверяет именно их правила
sk="sk-""ant-api03-ab12cd34ef56gh78ij90"; gh="ghp_""ab12cd34ef56gh78ij90kl12mn34op56qr78"
pat="gith""ub_pat_""11abcdefg0abcdefghij_klmnopqrstuvwxyz0123456789"; ak="AKIA""IOSFODNN7EXAMPLE"
hex="0123456789abcdef0123456789abcdef0123"; b64="dGhpc0lzQUxvbmdCYXNlNjRTZWNyZXQ0dGVzdFhZ"
say A -tmp-m1 m1 "маскаа1 ключ $sk конец"
say A -tmp-m1 m2 "маскаб2 токен $gh конец"
say A -tmp-m1 m3 "маскав3 доступ $pat конец"
say A -tmp-m1 m4 "маскаг4 облако $ak конец"
say A -tmp-m1 m5 "маскад5 хеш $hex конец"
say A -tmp-m1 m6 "маскае6 данные $b64 конец"
say A -tmp-m1 m7 "маскаж7 password=hunter2value конец"
say A -tmp-m1 m8 "масказ8 token=abcd1234 и secret=zzz9 конец"
plain="Hello-World-Of-Long-Words-Here-Again /Users/artemk/sessync/lib/find.py пароль: не трогать"
say A -tmp-m1 m9 "маскаи9 $plain"
for pair in "а1:$sk" "б2:$gh" "в3:$pat" "г4:$ak" "д5:$hex" "е6:$b64" "ж7:hunter2value" "з8:abcd1234"; do
  w="маска${pair%%:*}"; v="${pair#*:}"
  out=$(ss A find "$w")
  check "маска: $w — сессия найдена" grep -q 'claude -r m' <<<"$out"
  check "маска: $w — значение скрыто" sh -c '! printf "%s" "$1" | grep -qF -- "$2"' _ "$out" "$v"
  check "маска: $w — стоит ***" grep -qF '***' <<<"$out"
  check "маска: $w --no-mask показывает значение" sh -c "$(declare -f ss); T='$T' here='$here'; ss A find --no-mask '$w' | grep -qF -- '$v'"
done
out=$(ss A find масказ8); check "маска: secret= тоже скрыт" sh -c '! printf "%s" "$1" | grep -qF zzz9' _ "$out"
out=$(ss A find маскаи9)
check "маска: обычный текст не портится" grep -qF "$plain" <<<"$out"
check "маска: у обычного текста нет ***" sh -c '! printf "%s" "$1" | grep -qF "***"' _ "$out"
out=$(ss A find --raw маскаа1)
check "маска: и с --raw ключ скрыт" sh -c '! printf "%s" "$1" | grep -qF -- "$2"' _ "$out" "$sk"

echo "== Права файлов: только владелец, как у транскриптов Claude Code"
perm() { stat -f %Lp "$1"; }
check "индекс поиска — 700" test "$(perm "$T/A/cache/sessync/find")" = 700
check "файлы индекса — 600" test "$(perm "$(find "$T/A/cache/sessync/find/text" -type f | head -1)")" = 600
check "состояние sessync — 700" test "$(perm "$T/B/state/sessync")" = 700
check "чужая история промптов — 600" test "$(perm "$(find "$T/B/state/sessync/history" -type f | head -1)")" = 600
check "скачанные сессии — 600" test "$(perm "$T/B/projects/-tmp-p1/s4.jsonl")" = 600

echo "== install.sh и uninstall.sh"
H="$T/home"; mkdir -p "$H/.claude" "$H/.local/bin"
cat > "$H/.claude/settings.json" <<'JSON'
{
  "model": "opus",
  "hooks": {
    "SessionStart": [{"hooks": [{"type": "command", "command": "echo чужой hook"}]},
                     {"matcher": "startup|resume", "hooks": [{"type": "command", "command": "[ -x ~/.local/bin/cc-sync ] && ~/.local/bin/cc-sync hook start || true"}]}],
    "Stop": [{"hooks": [{"type": "command", "command": "echo stop"}]}]
  }
}
JSON
ln -s "$here/bin/cc-sync" "$H/.local/bin/cc-sync"; ln -s "$here/bin/cc-find" "$H/.local/bin/cc-find"   # версия до 2.0
inst() { HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" SESSYNC_SKIP_BREW=1 "$here/$1"; }
check "install.sh" inst install.sh
s="$H/.claude/settings.json"
check "hook старта добавлен" jq -e '[.hooks.SessionStart[].hooks[].command] | any(test("sessync hook start"))' "$s"
check "hook конца добавлен" jq -e '[.hooks.SessionEnd[].hooks[].command] | any(test("sessync hook end"))' "$s"
check "старый hook cc-sync убран" jq -e '[.hooks[][].hooks[].command] | all(test("cc-sync") | not)' "$s"
check "чужие hook'и на месте" jq -e '([.hooks.SessionStart[].hooks[].command] | index("echo чужой hook")) and .hooks.Stop' "$s"
check "срок хранения поднят" jq -e '.cleanupPeriodDays == 36500' "$s"
check "команда в ~/.local/bin" test -L "$H/.local/bin/sessync"
check "старые команды cc-sync и cc-find убраны" test ! -L "$H/.local/bin/cc-sync" -a ! -L "$H/.local/bin/cc-find"
check "повторный install.sh ничего не меняет" sh -c "HOME='$H' CLAUDE_CONFIG_DIR='$H/.claude' SESSYNC_SKIP_BREW=1 '$here/install.sh' | grep -q 'уже на месте'"
check "uninstall.sh" inst uninstall.sh
check "hook'и sessync убраны" jq -e '[.hooks[]?[]?.hooks[]?.command] | all(test("sessync") | not)' "$s"
check "чужие hook'и остались" jq -e '([.hooks.SessionStart[].hooks[].command] | index("echo чужой hook")) and .hooks.Stop' "$s"
check "команда убрана" test ! -e "$H/.local/bin/sessync"
echo '{"hooks": {"SessionStart": [{"matcher": "без hooks"}]}}' > "$T/dotfiles/s2.json"
rm "$s"; ln -s "$T/dotfiles/s2.json" "$s"
check "install.sh: запись hook'а без поля hooks не ломает jq" inst install.sh
check "install.sh: settings.json-ссылка осталась ссылкой" test -L "$s"
check "install.sh: hook записан в файл по ссылке" jq -e '[.hooks.SessionStart[].hooks[]?.command] | any(test("sessync hook start"))' "$T/dotfiles/s2.json"
rm "$s"; printf '{ "model": "opus", сломано\n' > "$s"
check "install.sh: settings.json с ошибкой — отказ" not inst install.sh
check "install.sh: settings.json с ошибкой не тронут" grep -q 'сломано' "$s"

echo "== conflicts --delete: копия, которую не удалить, — не «удалено»"
mac D
ro="$T/D/projects/-tmp-p5/ro"; mkdir -p "$ro" "$(dirname "$(stf D conflicts)")"
printf 'копия\n' > "$ro/s9.jsonl.conflict1"; echo "конфликт" > "$(stf D conflicts)"
chmod a-w "$ro"   # папка без права записи: rm не может удалить файл
check "копия не удалилась — код не 0" not run D conflicts --delete
check "назван файл, который не удалился" has D "Не удалено: .*s9\.jsonl\.conflict1" conflicts --delete
check "не написано «Копии удалены»" not has D "Копии удалены" conflicts --delete
check "копия на месте" test -e "$ro/s9.jsonl.conflict1"
check "метка конфликта осталась" test -e "$(stf D conflicts)"
chmod u+w "$ro"   # вернуть права, чтобы временная папка удалилась
check "после возврата прав копия удаляется, код 0" run D conflicts --delete
check "метка конфликта снята после удаления" test ! -e "$(stf D conflicts)"

# bash 3.2 кладёт here-string во временный файл: не создался — цикл по копиям молча пропускался.
# TMPDIR и текущая папка без записи; bash умеет уйти и в /tmp, поэтому ещё ulimit -f 0 — писать в файл нельзя
notmp() ( cd "$ro" && trap '' XFSZ && ulimit -f 0 && TMPDIR="$ro" run D conflicts --delete )
printf 'копия\n' > "$T/D/projects/-tmp-p5/s9.jsonl.conflict2"
chmod a-w "$ro"
check "временный файл не создать — код 0" notmp
check "временный файл не создать — копия всё равно удалена" test ! -e "$T/D/projects/-tmp-p5/s9.jsonl.conflict2"
# То же со счётчиками синхронизации: движок отдал «3 4 5 6», а в журнал и last шло «отправлено 0».
# Движок и всё, что пишет файлы, подменены: при ulimit -f 0 настоящая синхронизация не пройдёт
counts() {
  local out
  out=$(cd "$ro" && trap '' XFSZ && ulimit -f 0 && TMPDIR="$ro" at D "
    take_lock() { :; }; release_lock() { :; }; check_key() { HOME_CANON=\$HOME; }; engine() { echo '3 4 5 6'; }
    forget_settle() { :; }; merge_history() { :; }; clean_trash() { :; }; clean_originals() { :; }
    log() { echo \"\$*\"; }; sync_all" 2>&1)
  grep -q 'отправлено 3 (' <<<"$out" && grep -q 'получено 4 (' <<<"$out"
}
check "временный файл не создать — счётчики синхронизации не нули" counts
chmod u+w "$ro"

echo
if [ "$fails" -eq 0 ]; then echo "Все проверки прошли"; else echo "Не прошло: $fails"; exit 1; fi
