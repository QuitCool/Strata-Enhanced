# Re-fetch the CUDA 13.0.88 build toolchain pieces that strata-cvec-build.cmd needs.
# Only needed again after C:\cuda was deleted; the redistr archives go to D:\cuda-redist.
# Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File get-cuda-redist.ps1
$ErrorActionPreference = 'Stop'
$dest = 'D:\cuda-redist'
$root = 'C:\cuda\v13.0'
New-Item -ItemType Directory -Force -Path $dest, $root | Out-Null
$base = 'https://developer.download.nvidia.com/compute/cuda/redist'
$ProgressPreference = 'SilentlyContinue'

# nvcc + the pieces it drives; the toolchain ships them as separate components
$files = @(
    'cuda_nvcc/windows-x86_64/cuda_nvcc-windows-x86_64-13.0.88-archive.zip',
    'cuda_nvvm/windows-x86_64/libnvvm-windows-x86_64-13.0.88-archive.zip',
    'cuda_cudart/windows-x86_64/cuda_cudart-windows-x86_64-13.0.88-archive.zip',
    'cuda_crt/windows-x86_64/cuda_crt-windows-x86_64-13.0.88-archive.zip',
    'cuda_cuobjdump/windows-x86_64/cuda_cuobjdump-windows-x86_64-13.0.85-archive.zip',
    'cuda_cccl/windows-x86_64/cuda_cccl-windows-x86_64-13.0.85-archive.zip'
)
foreach ($f in $files) {
    $zip = Join-Path $dest (Split-Path $f -Leaf)
    if (-not (Test-Path $zip) -or (Get-Item $zip).Length -lt 100000) {
        "downloading $(Split-Path $f -Leaf)"
        Invoke-WebRequest -Uri "$base/$f" -OutFile $zip -TimeoutSec 1800
    }
    $tmp = Join-Path $dest ("x-" + [IO.Path]::GetFileNameWithoutExtension($zip))
    Expand-Archive -Path $zip -DestinationPath $tmp -Force
    Get-ChildItem (Join-Path $tmp '*-archive') -Directory | ForEach-Object {
        Get-ChildItem $_.FullName -Force | ForEach-Object { Copy-Item $_.FullName $root -Recurse -Force }
    }
    Remove-Item $tmp -Recurse -Force
}
# the toolkit layout has cub / cuda / thrust / nv beside include, the archive nests them under cccl
foreach ($n in 'cub', 'cuda', 'thrust', 'nv') {
    $link = Join-Path $root "include\$n"
    if ((Test-Path (Join-Path $root "include\cccl\$n")) -and -not (Test-Path $link)) {
        New-Item -ItemType Junction -Path $link -Target (Join-Path $root "include\cccl\$n") | Out-Null
    }
}
& "$root\bin\nvcc.exe" --version
"toolchain ready at $root"
