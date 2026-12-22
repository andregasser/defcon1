#!/bin/bash
set -euo pipefail

if [[ $(uname -s) != Darwin || $EUID == 0 ]]; then
  echo "Run this command on macOS as the user who opens the board." >&2
  exit 1
fi

umask 077
root="$HOME/.defcon1"
mkdir -p "$root"
if [[ ${1:-} != --locked ]]; then
  exec /usr/bin/lockf -t 0 "$root/install.lock" /bin/bash "$0" --locked
fi

cd "$(dirname "$0")/.."
label=local.defcon1.server
domain="gui/$(id -u)"
job="$domain/$label"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
logs="$HOME/Library/Logs/Defcon1"
mkdir -p "$agents" "$logs" "$root/app"
launchctl print "$domain" >/dev/null

# Preserve the installed board and port when updating from another shell.
setting() { plutil -extract "$1" raw -o - "$plist" 2>/dev/null || true; }
old_server=''
old_port=''
old_data=''
if [[ -f $plist ]]; then
  plutil -lint -s "$plist"
  old_server=$(setting ProgramArguments.1)
  old_port=$(setting EnvironmentVariables.DEFCON1_PORT)
  old_data=$(setting EnvironmentVariables.DEFCON1_DATA_DIR)
fi
port=${DEFCON1_PORT:-${old_port:-7777}}
data_dir=${DEFCON1_DATA_DIR:-${old_data:-$root/data}}
# Resolve relative settings against the checkout, just like npm start.
data_dir=$(node -p 'require("node:path").resolve(process.argv[1])' -- "$data_dir")
if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
  echo "Invalid DEFCON1_PORT: $port" >&2
  exit 1
fi

was_loaded=false
if launchctl print "$job" >/dev/null 2>&1; then
  [[ -f $plist ]] || { echo "Cannot update $job without its installed plist." >&2; exit 1; }
  was_loaded=true
elif nc -z 127.0.0.1 "$port"; then
  echo "Port $port is in use. Stop the foreground server or set DEFCON1_PORT." >&2
  exit 1
fi

npm install --include=dev --no-save --no-audit --no-fund
npm run build
release=$(mktemp -d "$root/app/release.XXXXXXXX")
switching=false
loaded_new=false
cleanup() {
  local status=$?
  if (( status != 0 )); then
    if $switching; then
      if $loaded_new; then launchctl bootout "$job"; fi
      if [[ -f $release/previous.plist ]]; then
        mv -f "$release/previous.plist" "$plist"
        if $was_loaded; then launchctl bootstrap "$domain" "$plist"; fi
      else
        rm -f "$plist"
      fi
    fi
    rm -rf "$release"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
cp -R dist server "$release/"
node_path=$(command -v node)
# plutil serializes paths as strings, including spaces and XML metacharacters.
new_plist="$release/agent.plist"
plutil -create xml1 "$new_plist"
put() { plutil -insert "$@" "$new_plist"; }
put Label -string "$label"
put ProgramArguments -array
put ProgramArguments.0 -string "$node_path"
put ProgramArguments.1 -string "$release/server/server.mjs"
put EnvironmentVariables -dictionary
put EnvironmentVariables.DEFCON1_DATA_DIR -string "$data_dir"
put EnvironmentVariables.DEFCON1_HOST -string 127.0.0.1
put EnvironmentVariables.DEFCON1_PORT -string "$port"
put KeepAlive -bool YES
put RunAtLoad -bool YES
put StandardOutPath -string "$logs/server.log"
put StandardErrorPath -string "$logs/server.err.log"
plutil -lint -s "$new_plist"

# Import the checkout once on a default first install, including its backups.
if [[ -z ${DEFCON1_DATA_DIR:-} && -z $old_data && ! -e $data_dir && -d data ]]; then
  mkdir "$release/seed"
  cp -R data/. "$release/seed/"
  mv "$release/seed" "$data_dir"
fi
mkdir -p "$data_dir"
if [[ "$(cd "$data_dir" && pwd -P)/" == "$(cd "$root/app" && pwd -P)/"* ]]; then
  echo "Choose a board directory outside $root/app so updates can prune old releases." >&2
  exit 1
fi
if [[ -f $plist ]]; then cp -p "$plist" "$release/previous.plist"; fi
if $was_loaded; then launchctl bootout "$job"; fi
switching=true
mv -f "$new_plist" "$plist"
launchctl bootstrap "$domain" "$plist"
loaded_new=true

url="http://127.0.0.1:$port"
# A separate foreground server may own the port. Verify the actual listener.
ready=false
for ((i=0; i<50; i++)); do
  pid=$(launchctl print "$job" | awk '$1 == "pid" && $2 == "=" {print $3}')
  if [[ -n $pid ]] && lsof -nP -a -p "$pid" -iTCP:"$port" -sTCP:LISTEN >/dev/null &&
     curl --noproxy '*' -fsS --max-time 2 "$url/api/health" >/dev/null; then
    ready=true
    break
  fi
  sleep 0.2
done
if ! $ready; then
  echo "Defcon 1 did not start on $url. See $logs/server.err.log." >&2
  exit 1
fi

switching=false
trap - EXIT INT TERM HUP
rm -f "$release/previous.plist"
# Only prune releases created by this installer. A hand-installed app may
# contain other files, including data, and stays in place.
previous=${old_server%/server/server.mjs}
if [[ ${previous%/*} == "$root/app" && ${previous##*/} =~ ^release\.[[:alnum:]]{8}$ && $previous != "$release" ]]; then
  rm -rf "$previous"
fi
echo "Defcon 1 is running at $url and will start at login. Board: $data_dir/board.json"
