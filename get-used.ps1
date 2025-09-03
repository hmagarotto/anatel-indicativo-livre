# get-used.ps1 — baixa base da Anatel e gera used.txt (indicativos já em uso), com memória otimizada

# ---------- CONFIG ----------
# Ajuste a URL abaixo para o zip mais recente do portal de dados abertos da Anatel.
# Você pode copiar a URL do get-used.sh do repositório original.
# EXEMPLO (SUBSTITUA pela URL atual!):
$url = 'https://www.anatel.gov.br/dadosabertos/paineis_de_dados/outorga_e_licenciamento/estacoes_licenciadas.zip'
# Limite de itens no buffer antes de gravar parcial no disco (evita alto uso de RAM):
$flushThreshold = 100000
# ---------------------------

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Garante o assembly para leitura de CSV com aspas/delimitadores
Add-Type -AssemblyName Microsoft.VisualBasic

$tmpZip  = Join-Path $PSScriptRoot 'anatel.zip'
$tmpDir  = Join-Path $PSScriptRoot 'anatel_tmp'
$tmpOut  = Join-Path $PSScriptRoot 'used_tmp.txt'
$outTxt  = Join-Path $PSScriptRoot 'used.txt'

# Limpa resíduos
foreach ($p in @($tmpZip, $tmpOut, $outTxt)) {
  if (Test-Path $p) { Remove-Item $p -Force }
}
if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force }

Write-Host "Baixando base da Anatel..."
Invoke-WebRequest -Uri $url -OutFile $tmpZip

Write-Host "Extraindo arquivos..."
Expand-Archive -Path $tmpZip -DestinationPath $tmpDir -Force

# Buffer global de indicativos (HashSet) + flush periódico
$indicativos  = New-Object System.Collections.Generic.HashSet[string]
$flushCount   = 0

function Flush-Buffer {
  param(
    [Parameter(Mandatory = $false)]
    [switch] $Final
  )
  if ($indicativos.Count -gt 0) {
    # grava incrementalmente (ordena e dedup localmente)
    $indicativos | Sort-Object -Unique | Add-Content -Path $tmpOut -Encoding UTF8
    $indicativos.Clear()
    $script:flushCount++
    if ($Final) {
      Write-Host "Flush final concluído."
    } else {
      Write-Host ("Flush #{0} (parcial) escrito em disco..." -f $flushCount)
    }
  }
}

function Get-Parser {
  param(
    [string] $Path,
    [string[]] $Delimiters
  )
  $p = New-Object Microsoft.VisualBasic.FileIO.TextFieldParser($Path, [System.Text.Encoding]::UTF8)
  $p.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
  $p.SetDelimiters($Delimiters)
  $p.HasFieldsEnclosedInQuotes = $true
  return $p
}

function Process-CsvStreaming {
  param(
    [string] $CsvPath
  )
  Write-Host "Processando: $CsvPath"

  # Tenta com ';' primeiro (mais comum nos datasets BR); se der ruim, tenta ','.
  $parsers = @(
    @{ Delims = @(';') },
    @{ Delims = @(',') }
  )

  $parsed = $false
  foreach ($cfg in $parsers) {
    $parser = $null
    try {
      $parser = Get-Parser -Path $CsvPath -Delimiters $cfg.Delims
      if ($parser.EndOfData) { $parser.Close(); continue }

      $headers = $parser.ReadFields()
      if (-not $headers -or $headers.Count -eq 0) { $parser.Close(); continue }

      # acha índices das colunas (case-insensitive)
      $colIndic   = -1
      $colServico = -1
      for ($i=0; $i -lt $headers.Count; $i++) {
        $h = [string]$headers[$i]
        if ($h -match '(?i)indic')   { $colIndic = $i }
        if ($h -match '(?i)servi')   { $colServico = $i }
      }

      if ($colIndic -lt 0) {
        # sem coluna de indicativo, não faz sentido continuar
        $parser.Close()
        continue
      }

      while (-not $parser.EndOfData) {
        $fields = $parser.ReadFields()
        if ($null -eq $fields -or $fields.Count -eq 0) { continue }

        # filtro por serviço, quando houver a coluna (mantém só radioamador)
        if ($colServico -ge 0) {
          $srv = [string]$fields[$colServico]
          if ($srv -and ($srv -notmatch '(?i)radio.?amador')) { continue }
        }

        $val = ([string]$fields[$colIndic]).Trim()
        if ($val) {
          $null = $indicativos.Add($val.ToUpperInvariant())
        }

        if ($indicativos.Count -ge $flushThreshold) {
          Flush-Buffer
        }
      }

      $parser.Close()
      $parsed = $true
      break
    } catch {
      if ($parser) { $parser.Close() }
      # tenta próximo delimitador
    }
  }

  if (-not $parsed) {
    Write-Warning "Não foi possível parsear $CsvPath com ';' nem ','. Pulando."
  }
}

# Coleta todos CSVs dentro do zip extraído
$csvFiles = Get-ChildItem -Path $tmpDir -Recurse -File -Include *.csv
if (-not $csvFiles) {
  throw "Nenhum CSV encontrado no pacote baixado."
}

# Opcional: pré-filtrar por nome de arquivo (às vezes há planilhas auxiliares).
# Ex.: $csvFiles = $csvFiles | Where-Object { $_.Name -match '(?i)radioamador|estac' }

foreach ($csv in $csvFiles) {
  Process-CsvStreaming -CsvPath $csv.FullName
}

# flush final + sort/unique global para o used.txt
Flush-Buffer -Final
Write-Host "Consolidando resultado final..."
Get-Content -Path $tmpOut -Encoding UTF8 |
  Sort-Object -Unique |
  Set-Content -Path $outTxt -Encoding UTF8

Write-Host "Gerado $outTxt."
# limpeza opcional:
Remove-Item $tmpZip -Force
Remove-Item $tmpDir -Recurse -Force
Remove-Item $tmpOut -Force
