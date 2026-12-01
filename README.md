# NetBird Routing-Peer – Einrichtung und Härtung

Einrichtungs-Skript für NetBird-Routing-Peers auf **Ubuntu Server 26.04 / 24.04 LTS** (Minimalinstallation).

Es installiert NetBird aus dem offiziellen Repository, verbindet mit einem Setup-Key und härtet das System
(orientiert an CIS Level 1):

- Firewall (nftables): eingehend alles zu, außer über die NetBird-Schnittstelle
- SSH nur per Schlüssel, kein Root-Login, nur über NetBird erreichbar
- automatische Sicherheits- und NetBird-Updates mit nächtlichem Neustart bei Bedarf
- Kernel-/Netzwerkparameter, unnötige Dienste und Kernel-Module deaktiviert, AppArmor, auditd

## Verwendung

Den fertigen Befehl (inkl. Prüfsumme und Setup-Key) zeigt das Zugriffsportal auf der Kundenseite an.
Immer eine **versionierte** Adresse (Tag) verwenden und die Prüfsumme prüfen:

```bash
curl -fsSLo setup-router.sh https://raw.githubusercontent.com/frankgratz/netbird-router/v1.0.0/setup-router.sh
echo "<SHA256>  setup-router.sh" | sha256sum -c -
sudo bash setup-router.sh --setup-key <KEY> --hostname router-<kunde> [--ssh-key "ssh-ed25519 AAAA… name"]
```

`sudo bash setup-router.sh --help` zeigt alle Optionen. Ohne `--setup-key` erneut ausgeführt, wird nur die
Härtung aktualisiert.

Dieses Repository enthält keine Zugangsdaten. Änderungen am Skript werden im Zugriffsportal gepflegt und
hier als neues Tag veröffentlicht.
