@echo off
setlocal
rem Build strata-q4-lite with the control-vector support of Strata PR #9134 (Feat/q4lite cvec).
set "CU=C:\cuda\v13.0"
set "SRC=C:\Users\quita\strata-cvec\engine\src\q4lite"
set "BUILD=D:\strata-build\q4cvec"
set "PYSCRIPTS=C:\Users\quita\AppData\Local\Programs\Python\Python313\Scripts"

if not exist "%CU%\bin\nvcc.exe" ( echo [x] no nvcc & exit /b 2 )
if not exist "%SRC%\CMakeLists.txt" ( echo [x] no source & exit /b 2 )

call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul
set "PATH=%PYSCRIPTS%;%CU%\bin;%PATH%"
set "CUDA_PATH=%CU%"

echo === configure ===
cmake -G Ninja -S "%SRC%" -B "%BUILD%" ^
  -DCMAKE_BUILD_TYPE=Release ^
  -DQ4LITE_CUDA_ARCH=86 ^
  -DQ4LITE_BW_Q4=ON ^
  -DCMAKE_CUDA_COMPILER="%CU%\bin\nvcc.exe" ^
  -DCUDAToolkit_ROOT="%CU%"
if errorlevel 1 exit /b 3

echo === build (strata-q4-lite) ===
cmake --build "%BUILD%" --target strata-q4-lite -j 6
if errorlevel 1 exit /b 4

echo === built ===
for %%F in ("%BUILD%\strata-q4-lite.exe") do echo   %%~fF  %%~zF bytes
"%BUILD%\strata-q4-lite.exe" --features
