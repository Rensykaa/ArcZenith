#!/bin/env bash
COMMIT_MESSAGE=$(printf "%s" "$COMMIT_MESSAGE" | tr -d "\`\\\\")

msg="*$TITLE*
\\#ci\\_$VERSION
\`\`\`
$COMMIT_MESSAGE
\`\`\`
[Commit]($COMMIT_URL)
[Workflow run]($RUN_URL)
"

file="$1"
thumbnail="$GITHUB_WORKSPACE/logo.jpg"

if [ ! -f "$file" ]; then
    echo "error: File not found" >&2
    exit 1
fi

ok_count=0
fail_count=0
for entry in "channel:$CHAT_ID" "dm:$CHAT_ID_DM"; do
    name="${entry%%:*}"
    target="${entry#*:}"
    [ -n "$target" ] || continue
    if [ "$name" = channel ] && [ "$GITHUB_REF_NAME" != feat/ramd ]; then continue; fi
    resp=$(curl -s --max-time 120 --retry 3 --retry-delay 5 --retry-all-errors "https://api.telegram.org/bot$BOT_TOKEN/sendDocument" \
        -F document=@"$file" \
        --form-string chat_id="$target" \
        --form-string "disable_web_page_preview=true" \
        --form-string "parse_mode=markdownv2" \
        -F thumb=@"$thumbnail" \
        --form-string "caption=$msg")
    rc=$?
    if printf '%s' "$resp" | grep -q '"ok":true'; then
        echo "telegram[$name]: sent"
        ok_count=$((ok_count + 1))
    else
        desc=$(printf '%s' "$resp" | grep -o '"description":"[^"]*"' | head -n 1)
        echo "::warning::telegram[$name]: send failed (curl rc=$rc) $desc"
        fail_count=$((fail_count + 1))
    fi
done

if [ "$ok_count" -eq 0 ]; then
    echo "::error::telegram: no target received the file (sent=0 failed=$fail_count)"
fi
exit 0
