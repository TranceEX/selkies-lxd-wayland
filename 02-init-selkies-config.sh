#!/bin/bash
set -e

# Device permissions if mapped into container
mkdir -pm1777 /dev/input
for i in $(seq 0 3); do
  if [ -e "/dev/input/js$i" ]; then
    chmod 777 "/dev/input/js$i"
  fi
  if [ -e "/dev/input/event$((1000+i))" ]; then
    chmod 777 "/dev/input/event$((1000+i))"
  fi
done

LXC_TITLE="${LXC_TITLE:-$(hostname -s 2>/dev/null || true)}"
[ -z "$LXC_TITLE" ] && LXC_TITLE="Selkies"
SAFE_TITLE=$(printf '%s' "$LXC_TITLE" | sed 's/\\/\\\\/g; s/"/\\"/g')

# Manifest creation for web app
MANIFEST_CONTENT="{
  \"name\": \"${SAFE_TITLE}\",
  \"short_name\": \"${SAFE_TITLE}\",
  \"manifest_version\": 2,
  \"version\": \"1.0.0\",
  \"display\": \"fullscreen\",
  \"background_color\": \"#000000\",
  \"theme_color\": \"#000000\",
  \"icons\": [
    {
      \"src\": \"icon.png\",
      \"type\": \"image/png\",
      \"sizes\": \"180x180\"
    }
  ],
  \"start_url\": \"/\"
}"

if [ -d "/usr/share/selkies/web" ]; then
  echo "$MANIFEST_CONTENT" > /usr/share/selkies/web/manifest.json
fi

if [ -d "/usr/share/selkies/www" ]; then
  echo "$MANIFEST_CONTENT" > /usr/share/selkies/www/manifest.json
fi

echo "Selkies configuration initialization completed successfully."
