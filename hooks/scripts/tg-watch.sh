#!/usr/bin/env bash
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

# tg-watch — сторож muse-tg-bot по офисному стандарту (muse-office/library/docs/muse-tg-bot-channel.md)
# Опрос 60 с: самолечение демона + проверка ящика + зеркало в «Telegram Chanel».
#
# Самолечение: юнит в /etc не переживает замену VM; рендер хранится в
# ~/.config/muse-tg-bot/muse-tg-bot.service (домашний каталог выживает).
# Если службы нет/неактивна — копируем юнит в /etc, daemon-reload, enable, start.
# При dry run самолечение пропускается.
#
# Зеркало: скрипт на каждом опросе сканирует файловый ящик напрямую
# (inbox/new+cur+done и outbox/sent), а не отчёты агентов, поэтому в зеркало
# попадает каждый обмен — кто бы ни обработал сообщение (главный чат, боковой
# чат, воркер сторожа). Записи, ещё не отмеченные в
# ~/hooks/state/tg-watch-mirrored.txt, уходят в wake payload полными текстами;
# воркер после публикации каждой записи отмечает её tg-mirror-ack.sh.
# Неотмеченное повторяется на следующем опросе — зеркало не теряется.

UNIT_SRC="$HOME/.config/muse-tg-bot/muse-tg-bot.service"
UNIT_DST="/etc/systemd/system/muse-tg-bot.service"
MUSE_TG="$HOME/.local/bin/muse-tg"
[ -x "$MUSE_TG" ] || MUSE_TG="$HOME/.local/share/muse-tg-bot/venv/bin/muse-tg"
BOT_HOME="$HOME/.local/share/muse-tg-bot"
ACK_FILE="$HOME/hooks/state/tg-watch-mirrored.txt"
DRY="${HATCH_HOOK_DRY_RUN:-0}"
healed=0
heal_failed=0

mkdir -p "$HOME/hooks/state"
touch "$ACK_FILE"

acked() { grep -qxF "$1" "$ACK_FILE"; }

# --- самолечение -------------------------------------------------------------
if [[ "$DRY" != "1" ]]; then
  if [[ ! -f "$UNIT_DST" ]] || ! systemctl is-active --quiet muse-tg-bot 2>/dev/null; then
    if [[ -f "$UNIT_SRC" ]]; then
      log "self-heal: service missing/inactive, restoring unit" '{}'
      cp "$UNIT_SRC" "$UNIT_DST" 2>/dev/null || true
      systemctl daemon-reload 2>/dev/null || true
      systemctl enable muse-tg-bot.service >/dev/null 2>&1 || true
      if systemctl start muse-tg-bot.service 2>/dev/null || systemctl restart muse-tg-bot.service 2>/dev/null; then
        healed=1
        sleep 3
      else
        heal_failed=1
      fi
    else
      heal_failed=1
      log "self-heal: unit backup missing in home" '{}'
    fi
  fi
else
  log "dry run: self-heal skipped" '{}'
fi

# --- сбор незеркалированных записей ------------------------------------------
tmp_inc="$(mktemp)"; tmp_out="$(mktemp)"
trap 'rm -f "$tmp_inc" "$tmp_out"' EXIT

for f in "$BOT_HOME"/inbox/new/*.json "$BOT_HOME"/inbox/cur/*.json "$BOT_HOME"/inbox/done/*.json; do
  [[ -f "$f" ]] || continue
  id="$(jq -r '.id // empty' "$f" 2>/dev/null || true)"
  [[ -n "$id" ]] || continue
  acked "in:$id" && continue
  cat "$f" >> "$tmp_inc"
done

for f in "$BOT_HOME"/outbox/sent/*.json; do
  [[ -f "$f" ]] || continue
  oid="$(jq -r '.out_id // empty' "$f" 2>/dev/null || true)"
  [[ -n "$oid" ]] || continue
  acked "out:$oid" && continue
  cat "$f" >> "$tmp_out"
done

inc_json="$(jq -s '[.[] | {id, from:(.from_name // ""), date:(.date // ""), text:(.text // .caption // ""), status:(.status // "")}] | sort_by(.date) | .[:10]' "$tmp_inc")"
out_json="$(jq -s '[.[] | {out_id, reply_to:(.reply_to // ""), sent_at:(.sent_at // ""), text:(.text // "")}] | sort_by(.sent_at) | .[:10]' "$tmp_out")"
inc_n="$(printf '%s' "$inc_json" | jq 'length')"
out_n="$(printf '%s' "$out_json" | jq 'length')"

# --- ящик: новые и зависшие ----------------------------------------------------
stale=""
if [[ -d "$BOT_HOME/inbox/cur" ]]; then
  stale="$(find "$BOT_HOME/inbox/cur" -type f -mmin +15 2>/dev/null | head -n 1 || true)"
fi

has_new=0
if "$MUSE_TG" check >/dev/null 2>&1; then has_new=1; fi

payload="$(jq -cn \
  --argjson messages "$inc_json" \
  --argjson replies "$out_json" \
  --argjson healed "$healed" \
  --argjson heal_failed "$heal_failed" \
  --argjson has_new "$has_new" \
  --arg stale "$stale" \
  '{messages:$messages, replies:$replies, healed:($healed==1), heal_failed:($heal_failed==1), has_new:($has_new==1), stale_cur:$stale}')"

if [[ "$inc_n" -gt 0 || "$out_n" -gt 0 ]]; then
  wake "mirror_pending" "$payload"
fi
if [[ -n "$stale" ]]; then
  wake "stale_inbox_cur" "$payload"
fi
if [[ "$has_new" -eq 1 ]]; then
  wake "new_telegram_messages" "$payload"
fi
if [[ "$healed" -eq 1 ]]; then
  wake "daemon_self_healed" "$payload"
fi
if [[ "$heal_failed" -eq 1 ]]; then
  wake "daemon_down_heal_failed" "$payload"
fi

silent "ok" '{}'
