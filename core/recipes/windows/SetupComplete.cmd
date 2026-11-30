@echo off
if not exist C:\terrarium mkdir C:\terrarium
echo setupcomplete ran %date% %time% > C:\terrarium\setupcomplete.txt
rem The helper runs elevated, so only SYSTEM and Administrators may change its folder: one made under C:\ would let any
rem signed-in user replace it. By SID, as the groups' names are localized.
icacls C:\terrarium /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-5-32-545:(OI)(CI)RX >> C:\terrarium\setupcomplete.txt 2>&1
rem No hibernation, and so no Fast Startup: Start's Shut down would otherwise save a hibernated kernel, which a later start
rem (other memory, a new EFI variable store) cannot resume, so the guest resets at the logo again and again.
powercfg /hibernate off >> C:\terrarium\setupcomplete.txt 2>&1
rem At the account's logon, in its session (the clipboard needs one); /it needs no stored password.
schtasks /create /tn terrarium /sc onlogon /ru @USER@ /it /rl highest /tr C:\terrarium\terrarium-helper.exe /f >> C:\terrarium\setupcomplete.txt 2>&1
rem Without the task the helper never answers; Setup logs this exit status in Panther\UnattendGC\setupact.log.
if errorlevel 1 (
echo FAILED: schtasks exit %errorlevel% >> C:\terrarium\setupcomplete.txt
exit /b 1
)
