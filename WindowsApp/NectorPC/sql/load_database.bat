@echo off
rem Loads nector.sql into MySQL 5.5. You will be asked for the MySQL root password.
set "MYSQL=C:\Program Files\MySQL\MySQL Server 5.5\bin\mysql.exe"
if not exist "%MYSQL%" set "MYSQL=mysql"
"%MYSQL%" -u root -p < "%~dp0nector.sql"
if errorlevel 1 (echo. & echo FAILED - see the message above.) else (echo. & echo Database "nector" is ready.)
pause
