@echo off
title ArtCraft Suite for iPadOS - GitHub Builder Setup
echo ========================================================
echo   ArtCraft Suite for iPadOS (All 15 Desktop Apps)
echo ========================================================
echo.
echo Step 1: Go to https://github.com/new in your browser
echo Step 2: Type a repository name (for example: craft-ipad-apps)
echo Step 3: Choose "Public" (required for free GitHub Pages) and click "Create repository"
echo Step 4: Copy the repository URL (e.g. https://github.com/YOUR-NAME/craft-ipad-apps.git)
echo.
set /p REPO_URL="Paste your GitHub repository URL here and press Enter: "

if "%REPO_URL%"=="" (
    echo No URL entered. Exiting.
    pause
    exit /b 1
)

git remote remove origin 2>nul
git remote add origin "%REPO_URL%"
git branch -M main
echo.
echo Uploading your ArtCraft Suite for iPadOS project to GitHub...
git push -u origin main

echo.
echo ========================================================
echo Done! Now open your GitHub repository in your browser,
echo click the "Actions" tab at the top, and wait for both
echo workflows to finish:
echo   - Cloud Hub (GitHub Pages): all 15 live iPad Web Apps
echo   - Native .ipa Suite (Releases): all 15 sideloadable .ipa files
echo ========================================================
pause
