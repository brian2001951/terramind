@echo off
rem TerraMind: start the web server inside WSL (Ubuntu) and open the browser
start "TerraMind server" /min wsl.exe -d Ubuntu --cd /home/min/terramind/terramind -- bash -lc "source .venv/bin/activate && python app.py"
timeout /t 4 >nul
start "" http://localhost:5000
