#!/bin/bash
set -Eeuo pipefail

trap 'echo "FEHLER: Abbruch in Zeile $LINENO" >&2' ERR

# ---- 1. Root erforderlich ----
if [[ "$EUID" -ne 0 ]]; then
    echo "FEHLER: Bitte als root ausführen" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

is_installed() {
    local status
    status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" || return 1
    [[ "$status" == "install ok installed" ]]
}

# ---- 2. Proxmox-Systeme überspringen ----
for pkg in pve-manager proxmox-backup-server proxmox-mailgateway; do
    if is_installed "$pkg"; then
        echo "OK (SKIP): Proxmox erkannt ($pkg)"
        exit 0
    fi
done

# ---- 3. Gleichzeitige Aufrufe dieses Skripts verhindern ----
exec 9>/run/lock/trmm-auto-upgrades.lock

if ! flock -n 9; then
    echo "OK (SKIP): Ein Update-Lauf ist bereits aktiv"
    exit 0
fi

# ---- 4. Temporäres Protokoll und Fehlerbehandlung ----
UPDATE_LOG="$(mktemp /tmp/trmm-apt-update.XXXXXX)"
trap 'rm -f -- "$UPDATE_LOG"' EXIT

# ---- 5. Paketlisten aktualisieren, bei Listensperre erneut versuchen ----
update_package_lists() {
    local deadline=$((SECONDS + 180))
    local rc remaining pause

    while true; do
        echo "Aktualisiere Paketlisten..."

        if LC_ALL=C apt-get \
            -o APT::Update::Error-Mode=any \
            update > "$UPDATE_LOG" 2>&1; then
            cat "$UPDATE_LOG"
            return 0
        else
            rc=$?
        fi

        cat "$UPDATE_LOG" >&2

        # Nur bei belegter APT-Listensperre erneut versuchen.
        # Quellen-, Signatur- und andere Fehler nicht wiederholen.
        if ! grep -Eq \
            '^E: Could not get lock /var/lib/apt/lists/lock([ .]|$)' \
            "$UPDATE_LOG"; then
            echo "FEHLER: apt-get update fehlgeschlagen (Exit $rc)" >&2
            return "$rc"
        fi

        remaining=$((deadline - SECONDS))

        if (( remaining <= 0 )); then
            echo "FEHLER: APT-Listensperre nach maximal 180 Sekunden weiterhin belegt" >&2
            return "$rc"
        fi

        pause=10
        if (( remaining < pause )); then
            pause="$remaining"
        fi

        echo "WARNUNG: APT belegt. Neuer Versuch in ${pause}s; verbleibende Wartezeit ${remaining}s."
        sleep "$pause"
    done
}

# ---- 6. Update-Policy setzen ----
# TRMM übernimmt die Ausführung.
# Vorhandene systemd-Timer werden nicht verändert.
cat > /etc/apt/apt.conf.d/99zz-local-custom <<'EOF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";

// Alle eingerichteten APT-Quellen einschließlich Fremdquellen
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;

Unattended-Upgrade::Origins-Pattern {
    "origin=*";
};

// Wazuh-Agent separat passend zum Manager aktualisieren.
// Bestehende Blacklist-Einträge bleiben erhalten.
Unattended-Upgrade::Package-Blacklist {
    "^wazuh-agent$";
};

// Keine automatischen Host-Reboots durch unattended-upgrades
Unattended-Upgrade::Automatic-Reboot "false";

// Alte Kernel und neu überflüssige Abhängigkeiten entfernen
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";

// Kein allgemeines automatisches autoremove
Unattended-Upgrade::Remove-Unused-Dependencies "false";
EOF

# ---- 7. Dienstneustarts konfigurieren ----
mkdir -p /etc/needrestart/conf.d

cat > /etc/needrestart/conf.d/99zz-local-auto-restart.conf <<'EOF'
# Betroffene Dienste automatisch neu starten
$nrconf{restart} = 'a';

# Bestehende Ausnahmen erhalten und TRMM-Agenten ausnehmen
$nrconf{override_rc}{qr(^tacticalagent(?:\.service)?$)} = 0;

# Wiederholte wirkungslose Neustarts wegen alter Container-Shims vermeiden.
# Container-/Shim-Neustarts müssen separat koordiniert werden.
$nrconf{override_rc}{qr(^containerd(?:\.service)?$)} = 0;

# Kernel-Hinweise ohne Bestätigungsdialog ausgeben
$nrconf{kernelhints} = -1;
EOF

# ---- 8. Effektive Reboot-Policy prüfen ----
reboot_policy=""
eval "$(apt-config shell reboot_policy Unattended-Upgrade::Automatic-Reboot)"

if [[ "$reboot_policy" != "false" ]]; then
    echo "FEHLER: Automatische Host-Reboots sind nicht deaktiviert" >&2
    exit 1
fi

# ---- 9. Paketlisten mit Wiederholungslogik aktualisieren ----
update_package_lists

# ---- 10. Paketstatus prüfen, keine automatische Reparatur ----
echo "Prüfe Paketstatus..."

if ! audit_output="$(dpkg --audit 2>&1)"; then
    echo "FEHLER: Paketstatus konnte nicht geprüft werden" >&2
    echo "$audit_output" >&2
    exit 1
fi

if [[ -n "$audit_output" ]]; then
    echo "FEHLER: Unvollständiger oder inkonsistenter Paketstatus" >&2
    echo "$audit_output" >&2
    echo "Bitte Paketstatus manuell prüfen und reparieren." >&2
    exit 1
fi

# ---- 11. Fehlende Pakete installieren ----
missing=()

for pkg in unattended-upgrades needrestart; do
    if is_installed "$pkg"; then
        echo "OK: $pkg installiert"
    else
        missing+=("$pkg")
    fi
done

if (( ${#missing[@]} > 0 )); then
    echo "Installiere fehlende Pakete: ${missing[*]}"

    apt-get \
        -o DPkg::Lock::Timeout=180 \
        install -y "${missing[@]}"

    for pkg in "${missing[@]}"; do
        if ! is_installed "$pkg"; then
            echo "FEHLER: $pkg wurde nicht installiert" >&2
            exit 1
        fi
    done
fi

# ---- 12. Updates direkt ausführen ----
# Direkter Aufruf trotz deaktivierter APT::Periodic-Automatik.
# Paket-Holds und bestehende Blacklist-Einträge bleiben wirksam.
echo "Installiere Updates einschließlich Fremdquellen..."
unattended-upgrade -v

# ---- 13. Verbleibende Dienstneustarts durchführen ----
echo "Prüfe auf erforderliche Dienstneustarts..."
needrestart -r a

# ---- 14. Ergebnis ----
echo "OK: Update-Lauf abgeschlossen"
echo "OK: Dienstneustarts gemäß needrestart-Policy behandelt"
echo "OK: tacticalagent und containerd von needrestart-Neustarts ausgenommen"
echo "OK: wazuh-agent von unattended-upgrades ausgenommen"
echo "OK: Automatische Host-Reboots deaktiviert"

if [[ -f /run/reboot-required ]]; then
    echo "HINWEIS: Host-Reboot erforderlich, bitte separat durchführen"
fi

# ---- 15. PatchMon-Report (optional) ----
if [[ -x /usr/local/bin/patchmon-agent ]]; then
    if /usr/local/bin/patchmon-agent report; then
        echo "OK: PatchMon-Report gesendet"
    else
        echo "WARNUNG: patchmon-agent report fehlgeschlagen (Exit $?)" >&2
    fi
fi
exit 0
