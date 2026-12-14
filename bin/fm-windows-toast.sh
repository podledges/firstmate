#!/usr/bin/env bash
# fm-windows-toast.sh - raise one Windows toast notification from WSL.
#
# Usage:
#   fm-windows-toast.sh <title> <body>
#   fm-windows-toast.sh --help
#
# Firstmate runs inside a WSL2 distribution, so the Windows desktop is reached by
# invoking the Windows PowerShell already present on the host rather than by
# installing anything Windows-side. The toast goes out through the normal
# Windows notification API, so it lands in the notification centre like any other
# and obeys the captain's own notification settings.
#
# The title and body are passed as environment variables and never interpolated
# into the PowerShell source, so a tool name or version string cannot be read as
# code. WSLENV carries them across the boundary with no flag: the /u flag means
# "only when Windows invokes WSL", which is the opposite direction and silently
# delivers nothing.
#
# The toast is attributed to Windows PowerShell because that application
# identifier is already registered on any Windows host. Claiming a Firstmate
# identifier would mean registering a new Windows application, and an identifier
# Windows does not know is dropped without an error, which is the worst of both.
# The group name leads the title instead, so the captain still reads at a glance
# what the toast is about.
#
# Exit status is 0 only when PowerShell reported the toast as shown. Every
# failure is a refusal with a reason on stderr, never a silent success, because a
# notification path that quietly stops working is indistinguishable from nothing
# needing attention.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# A Windows side that will not answer must not hold a watcher check open.
TOAST_TIMEOUT_SECS=${FM_WINDOWS_TOAST_TIMEOUT_SECS:-25}

# The registered application identifier for Windows PowerShell: the Start Menu
# folder GUID followed by the shortcut path Windows installs by default.
TOAST_AUMID=${FM_WINDOWS_TOAST_AUMID:-'{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  cat <<'EOF'
Usage:
  fm-windows-toast.sh <title> <body>   raise one Windows toast notification
  fm-windows-toast.sh --help           print this help

Runs only under WSL, through the Windows PowerShell on the host. Refuses with a
reason on stderr when the Windows side cannot be reached, and never reports an
unsent toast as sent.

Environment:
  FM_WINDOWS_TOAST_AUMID          Windows application identifier to attribute the toast to.
  FM_WINDOWS_TOAST_TIMEOUT_SECS   Bound on the PowerShell call (default 25).
EOF
}

die() {
  printf 'fm-windows-toast: %s\n' "$1" >&2
  exit 1
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

[ "$#" -eq 2 ] || { usage >&2; exit 2; }
TITLE=$1
BODY=$2

[ -n "$TITLE" ] || die 'the title must not be empty'

case "$TOAST_TIMEOUT_SECS" in
  ''|*[!0-9]*|0) die 'FM_WINDOWS_TOAST_TIMEOUT_SECS must be a whole number of seconds above zero' ;;
esac

# Locate PowerShell. The interop PATH is the normal answer, and the default
# install path is the fallback for an environment that trimmed it.
POWERSHELL=$(command -v powershell.exe 2>/dev/null) || POWERSHELL=
if [ -z "$POWERSHELL" ]; then
  POWERSHELL=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
fi
[ -x "$POWERSHELL" ] \
  || die "no Windows PowerShell to raise a toast with: $POWERSHELL is not executable"

# -EncodedCommand carries the script as base64 UTF-16LE, so no quoting survives
# the WSL, Win32 and PowerShell boundaries to be misread, and no temporary file
# has to exist for the Windows side to read.
read -r -d '' TOAST_PS <<'PS' || true
$ErrorActionPreference = 'Stop'
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType=WindowsRuntime] | Out-Null
$template = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
$texts = $template.GetElementsByTagName('text')
$texts.Item(0).AppendChild($template.CreateTextNode($env:FM_TOAST_TITLE)) | Out-Null
$texts.Item(1).AppendChild($template.CreateTextNode($env:FM_TOAST_BODY)) | Out-Null
$toast = [Windows.UI.Notifications.ToastNotification]::new($template)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($env:FM_TOAST_AUMID).Show($toast)
Write-Output 'fm-toast-shown'
PS

ENCODED=$(printf '%s' "$TOAST_PS" | iconv -f UTF-8 -t UTF-16LE 2>/dev/null | base64 -w0 2>/dev/null) || ENCODED=
[ -n "$ENCODED" ] || die 'could not encode the toast command for PowerShell'

OUTPUT=$(
  FM_TOAST_TITLE="$TITLE" \
  FM_TOAST_BODY="$BODY" \
  FM_TOAST_AUMID="$TOAST_AUMID" \
  WSLENV='FM_TOAST_TITLE:FM_TOAST_BODY:FM_TOAST_AUMID' \
  fm_run_timed "$TOAST_TIMEOUT_SECS" "$POWERSHELL" \
    -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$ENCODED" 2>&1
)
STATUS=$?

if [ "$STATUS" -eq 124 ]; then
  die "the Windows side did not answer within ${TOAST_TIMEOUT_SECS}s"
fi

# PowerShell exits 0 for a script whose last statement failed in some hosts, so
# the marker the script prints is what proves the toast was handed to Windows.
case "$OUTPUT" in
  *fm-toast-shown*) exit 0 ;;
esac

die "PowerShell did not report the toast as shown: $(printf '%s' "$OUTPUT" | tr '\r\n' '  ')"
