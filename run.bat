@echo off
cd /d "%~dp0"
echo Starting DFPulse 3D Real-Time Traffic Visualizer...
start "" "%~dp0zig-out\bin\DFPulse.exe"
