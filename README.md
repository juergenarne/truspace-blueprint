# TruSpace Blueprint

Eigene TruSpace-Instanz ([openkfw/TruSpace](https://github.com/openkfw/TruSpace)) auf einem Ubuntu-Server,
auf dem Docker und nginx schon laufen.

## Installation

Voraussetzung: Der A-Record der Subdomain zeigt auf den Server.

```bash
scp install.sh swap.sh user@server:~
ssh user@server
sudo ./swap.sh                          # optional: 8G Swap, empfohlen bei 16 GB RAM + KI
sudo ./install.sh truspace.example.de
```

Die Zugangsdaten stehen danach in `/opt/truspace/ZUGANGSDATEN.txt`. Übertrag sie in einen Passwort-Manager und lösch die Datei.

Das KI-Modell (Standard `gemma3:1b`) lädt beim ersten Start im Hintergrund nach. Ein anderes Modell kannst du nur bei der Erstinstallation wählen:
`sudo OLLAMA_MODEL=gemma3:4b ./install.sh truspace.example.de`

## Was anders ist als bei `start.sh`

| Upstream (`start.sh`)                                     | Blueprint                                        |
|-----------------------------------------------------------|--------------------------------------------------|
| Alle Ports auf `0.0.0.0` (die IPFS-API ist dann offen im Netz) | Alle Ports nur auf `127.0.0.1`               |
| Bindet immer `docker-compose.build.yml` ein → Backend läuft als Dev-Build | Fertige Images aus `docker-compose.pull.yml` |
| IPFS-Gateway auf Host-Port 8080                           | Nicht veröffentlicht (nur intern genutzt)        |
| Interaktiver Assistent                                    | Kein Dialog, Secrets werden automatisch erzeugt  |
| Backend/WebUI starten nach einem Reboot nicht zuverlässig neu | `restart: unless-stopped`                     |

Die Änderungen stehen in `/opt/truspace/docker-compose.blueprint.yml`. Das Upstream-Repo selbst bleibt unverändert.

## Betrieb

```bash
cd /opt/truspace
sudo ./tsc ps                  # Status
sudo ./tsc logs -f backend     # Logs
sudo ./tsc restart backend     # Neustart eines Dienstes
```

**Update:** Einfach `sudo ./install.sh truspace.example.de` noch einmal ausführen. Das macht git pull, docker compose pull und up -d. Die `.env` bleibt dabei erhalten.

**Backup:** Alle Daten liegen in `/opt/truspace/volumes/` und `/opt/truspace/.env`.
```bash
sudo ./tsc stop && sudo tar czf /root/truspace-$(date +%F).tgz -C /opt/truspace .env volumes && sudo ./tsc start
```

**Open WebUI** (KI-Admin) ist nur über einen SSH-Tunnel erreichbar:
`ssh -L 3333:127.0.0.1:3333 user@server`, dann im Browser http://localhost:3333 öffnen.

**E-Mail-Versand (SMTP) einrichten:** `sudo ./smtp.sh` fragt die Zugangsdaten ab und schickt zuerst eine Testmail. Nur wenn die durchgeht, schreibt es die Werte in die `.env` und startet das Backend neu. Optional kannst du dabei festlegen, dass neue Konten erst nach einer E-Mail-Bestätigung freigeschaltet werden, und die Registrierung auf bestimmte Domains beschränken.
