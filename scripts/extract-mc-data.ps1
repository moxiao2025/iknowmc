#requires -Version 5.1
<#
.SYNOPSIS
    从本地 Minecraft 客户端提取方块、物品、实体等数据，生成 mcdata.html 使用的 JS 数据文件。

.DESCRIPTION
    数据来源（全部取自本地客户端，不联网）：
      - 方块：jar 内 assets/minecraft/blockstates/*.json
      - 物品：jar 内 assets/minecraft/items/*.json
      - 实体：中/英文语言文件里的 entity.minecraft.* 键
      - 生物：生成蛋物品 + jar 内实体类（animal/monster/ambient/npc/boss 包）
      - 药水：语言文件里的 item.minecraft.*potion.effect.* 键
      - 附魔：jar 内 data/minecraft/enchantment/*.json
      - 状态效果 / 生物群系：语言文件里的 effect.minecraft.* / biome.minecraft.* 键
      - 画：jar 内 data/minecraft/painting_variant/*.json
      - 唱片：jar 内 data/minecraft/jukebox_song/*.json
      - 中文名：资源索引对应的 assets/objects 中的 lang/zh_cn.json
      - 英文名：jar 内 assets/minecraft/lang/en_us.json
      - 图标：解析物品/方块模型引用的贴图，按内容哈希去重后输出到 images/mcdata/
      - 分类：方块物品只保留在方块类，生物只保留在生物类；方块/物品附带原版创造模式分组
      - 分组映射：scripts/creative-groups.json（由 extract-creative-groups.py 从 CreativeModeTabs 生成）

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\extract-mc-data.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\extract-mc-data.ps1 `
        -McDir "D:\MC\PCL\.minecraft" -Version "26.3-Fabric 0.20.1"
#>
[CmdletBinding()]
param(
    [string]$McDir = 'D:\MC\PCL\.minecraft',
    [string]$Version = '26.3-Fabric 0.20.1',
    [string]$OutDir = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$drawingAvailable = $true
try { Add-Type -AssemblyName System.Drawing } catch { $drawingAvailable = $false }

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'js\mcdata'
}
$IconDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'images\mcdata'
$GroupMapPath = Join-Path $PSScriptRoot 'creative-groups.json'

# 创造模式物品栏分组（由 extract-creative-groups.py 生成，可选）
$groupMap = @{}
$groupOrder = @()
if (Test-Path -LiteralPath $GroupMapPath) {
    try {
        $groupJson = Get-Content -LiteralPath $GroupMapPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($group in $groupJson.groups) { $groupOrder += [string]$group.title }
        foreach ($prop in $groupJson.items.PSObject.Properties) { $groupMap[$prop.Name] = [string]$prop.Value }
    }
    catch {
        Write-Warning "读取 $GroupMapPath 失败，将不生成创造模式分组字段：$($_.Exception.Message)"
        $groupMap = @{}
        $groupOrder = @()
    }
}
else {
    Write-Warning "未找到 $GroupMapPath，将不生成创造模式分组字段。"
}

$versionDir = Join-Path $McDir ('versions\' + $Version)
$jarPath = Join-Path $versionDir ($Version + '.jar')
if (-not (Test-Path -LiteralPath $jarPath)) {
    throw "找不到客户端 jar：$jarPath"
}

function Read-JsonFile([string]$Path) {
    return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function ConvertTo-Lookup([object]$Object) {
    $table = @{}
    foreach ($prop in $Object.PSObject.Properties) {
        $table[$prop.Name] = [string]$prop.Value
    }
    return $table
}

function Clean-Text([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    return ($Text -replace '§.', '').Trim()
}

function Get-PrettyId([string]$Id) {
    $text = $Id.Replace('_', ' ')
    return ([System.Globalization.CultureInfo]::InvariantCulture).TextInfo.ToTitleCase($text)
}

# 按顺序查找第一个非空翻译，找不到时返回 fallback
function Get-LocalizedName {
    param(
        [hashtable]$Map,
        [string[]]$Keys,
        [string]$Fallback
    )
    foreach ($key in $Keys) {
        if ($Map.ContainsKey($key)) {
            $value = Clean-Text $Map[$key]
            if ($value -ne '') { return $value }
        }
    }
    return $Fallback
}

function Convert-CamelToSnake([string]$Name) {
    $snake = $Name -creplace '([a-z0-9])([A-Z])', '$1_$2'
    return $snake.ToLowerInvariant()
}

# ---------- 读取版本信息与语言文件 ----------

$versionJsonPath = Join-Path $versionDir ($Version + '.json')
if (-not (Test-Path -LiteralPath $versionJsonPath)) {
    throw "找不到版本 json：$versionJsonPath"
}
$versionJson = Read-JsonFile $versionJsonPath

$assetIndexId = [string]$versionJson.assetIndex.id
if ([string]::IsNullOrWhiteSpace($assetIndexId)) {
    throw "版本 json 中缺少 assetIndex.id"
}
$assetIndexPath = Join-Path $McDir ('assets\indexes\' + $assetIndexId + '.json')
if (-not (Test-Path -LiteralPath $assetIndexPath)) {
    throw "找不到资源索引：$assetIndexPath"
}
$assetIndex = Read-JsonFile $assetIndexPath
$zhEntry = $assetIndex.objects.'minecraft/lang/zh_cn.json'
if ($null -eq $zhEntry) {
    throw "资源索引 $assetIndexId 中没有 zh_cn 语言文件"
}
$zhHash = [string]$zhEntry.hash
$zhLangPath = Join-Path $McDir ('assets\objects\' + $zhHash.Substring(0, 2) + '\' + $zhHash)
if (-not (Test-Path -LiteralPath $zhLangPath)) {
    throw "找不到中文语言文件：$zhLangPath"
}
$zh = ConvertTo-Lookup (Read-JsonFile $zhLangPath)

$zip = [System.IO.Compression.ZipFile]::OpenRead($jarPath)
try {

    function Read-ZipText([string]$Name) {
        $entry = $zip.GetEntry($Name)
        if ($null -eq $entry) { return $null }
        $reader = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8)
        try {
            return $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }

    $en = ConvertTo-Lookup ((Read-ZipText 'assets/minecraft/lang/en_us.json') | ConvertFrom-Json)

    # 收集所有 jar 条目名（目录条目的 Name 为空，跳过）
    $entryNames = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in $zip.Entries) {
        if (-not [string]::IsNullOrEmpty($entry.Name)) {
            $entryNames.Add($entry.FullName)
        }
    }

    # ---------- 图标：从模型文件解析代表贴图并复制到 images/mcdata ----------
    New-Item -ItemType Directory -Force -Path $IconDir | Out-Null

    $modelTextureCache = @{}
    $iconFileCache = @{}
    $iconHashSeen = @{}

    function Get-ModelTextureMap {
        param([string]$ModelId, [int]$Depth = 0)

        if ([string]::IsNullOrWhiteSpace($ModelId) -or $Depth -gt 12) { return @{} }
        if ($modelTextureCache.ContainsKey($ModelId)) { return $modelTextureCache[$ModelId] }

        $map = @{}
        $namespace = 'minecraft'
        $path = $ModelId
        $colon = $ModelId.IndexOf(':')
        if ($colon -ge 0) {
            $namespace = $ModelId.Substring(0, $colon)
            $path = $ModelId.Substring($colon + 1)
        }

        $modelText = Read-ZipText ("assets/$namespace/models/$path.json")
        if (-not [string]::IsNullOrWhiteSpace($modelText)) {
            try {
                $modelJson = $modelText | ConvertFrom-Json
                $parent = [string]$modelJson.parent
                if (-not [string]::IsNullOrWhiteSpace($parent)) {
                    $parentMap = Get-ModelTextureMap $parent ($Depth + 1)
                    foreach ($key in $parentMap.Keys) { $map[$key] = $parentMap[$key] }
                }
                if ($null -ne $modelJson.textures) {
                    foreach ($prop in $modelJson.textures.PSObject.Properties) {
                        $value = $prop.Value
                        # 1.21.9+ 的贴图值可能是 { "sprite": "minecraft:block/glass" } 形式
                        if ($null -ne $value -and $value -is [System.Management.Automation.PSCustomObject]) {
                            $value = [string]$value.sprite
                        }
                        $value = [string]$value
                        if (-not [string]::IsNullOrWhiteSpace($value) -and -not $value.StartsWith('#')) {
                            $map[$prop.Name] = $value
                        }
                    }
                }
            }
            catch { }
        }

        $modelTextureCache[$ModelId] = $map
        return $map
    }

    # 在物品定义 / 方块状态 JSON 中递归找第一个模型引用
    function Find-ModelReference {
        param($Node)

        if ($null -eq $Node) { return $null }
        if ($Node -is [string]) {
            if ($Node -match '^(?:minecraft:)?(?:block|item)/[a-z0-9_./-]+$') { return $Node }
            return $null
        }
        if ($Node -is [System.Management.Automation.PSCustomObject]) {
            foreach ($prop in $Node.PSObject.Properties) {
                $found = Find-ModelReference $prop.Value
                if ($found) { return $found }
            }
        }
        elseif ($Node -is [System.Array]) {
            foreach ($child in $Node) {
                $found = Find-ModelReference $child
                if ($found) { return $found }
            }
        }
        return $null
    }

    function Pick-ModelTexture {
        param([hashtable]$Map, [bool]$PreferLayer)

        if ($Map.Count -eq 0) { return $null }
        $order = @('all', 'side', 'top', 'front', 'texture', 'cross', 'end', 'bottom', 'particle')
        if ($PreferLayer) { $order = @('layer0') + $order }
        foreach ($key in $order) {
            if ($Map.ContainsKey($key)) { return [string]$Map[$key] }
        }
        foreach ($key in $Map.Keys) {
            $value = [string]$Map[$key]
            if (-not [string]::IsNullOrWhiteSpace($value) -and -not $value.StartsWith('#')) { return $value }
        }
        return $null
    }

    # 动画贴图是纵向多帧，取第一帧，避免在页面上被压扁
    function Get-FirstFrameBytes {
        param([string]$EntryPath, [int]$FrameHeight)

        if (-not $drawingAvailable) { return $null }
        try {
            $entry = $zip.GetEntry($EntryPath)
            if ($null -eq $entry) { return $null }
            $stream = $entry.Open()
            $image = [System.Drawing.Image]::FromStream($stream)
            try {
                $frameH = if ($FrameHeight -gt 0) { $FrameHeight } else { $image.Width }
                if ($frameH -le 0 -or $frameH -ge $image.Height) { return $null }

                $rect = New-Object System.Drawing.Rectangle(0, 0, $image.Width, $frameH)
                $bitmap = New-Object System.Drawing.Bitmap($image.Width, $frameH)
                try {
                    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
                    try {
                        $graphics.DrawImage($image, $rect, $rect, [System.Drawing.GraphicsUnit]::Pixel)
                    }
                    finally { $graphics.Dispose() }

                    $out = New-Object System.IO.MemoryStream
                    try {
                        $bitmap.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
                        return $out.ToArray()
                    }
                    finally { $out.Dispose() }
                }
                finally { $bitmap.Dispose() }
            }
            finally {
                $image.Dispose()
                $stream.Dispose()
            }
        }
        catch { return $null }
    }

    function Copy-ModelTexture {
        param([string]$TextureId)

        if ([string]::IsNullOrWhiteSpace($TextureId) -or $TextureId.StartsWith('#')) { return $null }
        if ($iconFileCache.ContainsKey($TextureId)) { return $iconFileCache[$TextureId] }

        $namespace = 'minecraft'
        $path = $TextureId
        $colon = $TextureId.IndexOf(':')
        if ($colon -ge 0) {
            $namespace = $TextureId.Substring(0, $colon)
            $path = $TextureId.Substring($colon + 1)
        }

        $entryPath = "assets/$namespace/textures/$path.png"
        $entry = $zip.GetEntry($entryPath)
        if ($null -eq $entry) {
            $iconFileCache[$TextureId] = $null
            return $null
        }

        $bytes = $null
        $metaText = Read-ZipText ($entryPath + '.mcmeta')
        if (-not [string]::IsNullOrWhiteSpace($metaText)) {
            try {
                $meta = $metaText | ConvertFrom-Json
                if ($null -ne $meta.animation) {
                    $frameHeight = 0
                    if ($null -ne $meta.animation.frameHeight) { $frameHeight = [int]$meta.animation.frameHeight }
                    $bytes = Get-FirstFrameBytes $entryPath $frameHeight
                }
            }
            catch { }
        }

        if ($null -eq $bytes) {
            $stream = $entry.Open()
            $memory = New-Object System.IO.MemoryStream
            try {
                $stream.CopyTo($memory)
                $bytes = $memory.ToArray()
            }
            finally {
                $memory.Dispose()
                $stream.Dispose()
            }
        }

        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $hashBytes = $sha1.ComputeHash($bytes)
            $hash = -join ($hashBytes | ForEach-Object { $_.ToString('x2') })
        }
        finally { $sha1.Dispose() }

        if (-not $iconHashSeen.ContainsKey($hash)) {
            [System.IO.File]::WriteAllBytes((Join-Path $IconDir ($hash + '.png')), $bytes)
            $iconHashSeen[$hash] = 'images/mcdata/' + $hash + '.png'
        }

        $iconFileCache[$TextureId] = $iconHashSeen[$hash]
        return $iconHashSeen[$hash]
    }

    function Get-IconFromModel {
        param([string]$ModelId)
        $map = Get-ModelTextureMap $ModelId 0
        $texture = Pick-ModelTexture $map $false
        if ($texture) { return Copy-ModelTexture $texture }
        return $null
    }

    function Resolve-McIcon {
        param([string]$Id, [bool]$IsBlock)

        # 1. 与物品 id 同名的 item 贴图
        $icon = Copy-ModelTexture ('minecraft:item/' + $Id)
        if ($icon) { return $icon }

        # 2. 物品定义里的模型（方块物品也能通过这里拿到 inventory 模型）
        $itemDef = Read-ZipText ("assets/minecraft/items/$Id.json")
        if (-not [string]::IsNullOrWhiteSpace($itemDef)) {
            try {
                $modelRef = Find-ModelReference ($itemDef | ConvertFrom-Json)
                if ($modelRef) {
                    $icon = Get-IconFromModel $modelRef
                    if ($icon) { return $icon }
                }
            }
            catch { }
        }

        if (-not $IsBlock) { return $null }

        # 3. 直接按 block/<id> 找模型
        $icon = Get-IconFromModel ('minecraft:block/' + $Id)
        if ($icon) { return $icon }

        # 4. 从方块状态里找第一个模型
        $blockstate = Read-ZipText ("assets/minecraft/blockstates/$Id.json")
        if (-not [string]::IsNullOrWhiteSpace($blockstate)) {
            try {
                $modelRef = Find-ModelReference ($blockstate | ConvertFrom-Json)
                if ($modelRef) {
                    $icon = Get-IconFromModel $modelRef
                    if ($icon) { return $icon }
                }
            }
            catch { }
        }

        # 5. 流体等没有模型，尝试常见贴图后缀
        foreach ($suffix in @('', '_still', '_top', '_side', '_front')) {
            $icon = Copy-ModelTexture ('minecraft:block/' + $Id + $suffix)
            if ($icon) { return $icon }
        }

        return $null
    }

    # ---------- 方块 ----------
    $blockIds = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $entryNames) {
        if ($name -match '^assets/minecraft/blockstates/([^/]+)\.json$') {
            $blockIds.Add($matches[1])
        }
    }
    $blockIds = @($blockIds | Sort-Object -Unique)
    $blockSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $blockData = New-Object 'System.Collections.Generic.List[object]'
    $blockIconCount = 0
    foreach ($id in $blockIds) {
        [void]$blockSet.Add($id)
        $enName = Get-LocalizedName $en @("block.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("block.minecraft.$id", "item.minecraft.$id") $enName
        # 墙上的旗帜没有独立翻译，复用对应旗帜的名字
        if ($id -match '^(.*)_wall_banner$') {
            $baseId = $matches[1] + '_banner'
            $baseEn = Get-LocalizedName $en @("block.minecraft.$baseId") ''
            $baseZh = Get-LocalizedName $zh @("block.minecraft.$baseId") ''
            if ($baseEn -ne '') { $enName = $baseEn + ' (Wall)' }
            if ($baseZh -ne '') { $zhName = $baseZh + '（墙）' }
        }
        $entry = [ordered]@{ id = $id; name = $zhName; en = $enName }
        if ($groupMap.ContainsKey($id)) { $entry['group'] = $groupMap[$id] }
        $icon = Resolve-McIcon $id $true
        if ($icon) {
            $entry['icon'] = $icon
            $blockIconCount++
        }
        $blockData.Add($entry)
    }

    # ---------- 物品 ----------
    $itemIds = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $entryNames) {
        if ($name -match '^assets/minecraft/items/([^/]+)\.json$') {
            $itemIds.Add($matches[1])
        }
    }
    $itemIds = @($itemIds | Sort-Object -Unique)
    $itemSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $itemData = New-Object 'System.Collections.Generic.List[object]'
    $itemIconCount = 0
    foreach ($id in $itemIds) {
        [void]$itemSet.Add($id)
        # 方块物品（BlockItem）统一保留在“方块”类，避免跨类别重复
        if ($blockSet.Contains($id)) { continue }

        $enName = Get-LocalizedName $en @("item.minecraft.$id", "block.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("item.minecraft.$id", "block.minecraft.$id") $enName
        $entry = [ordered]@{
            id   = $id
            name = $zhName
            en   = $enName
        }
        if ($groupMap.ContainsKey($id)) { $entry['group'] = $groupMap[$id] }
        $icon = Resolve-McIcon $id $false
        if ($icon) {
            $entry['icon'] = $icon
            $itemIconCount++
        }
        $itemData.Add($entry)
    }

    # ---------- 实体 ----------
    $entityIdSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($key in $zh.Keys) {
        if ($key -match '^entity\.minecraft\.([a-z0-9_]+)$') { [void]$entityIdSet.Add($matches[1]) }
    }
    foreach ($key in $en.Keys) {
        if ($key -match '^entity\.minecraft\.([a-z0-9_]+)$') { [void]$entityIdSet.Add($matches[1]) }
    }
    $entityIds = @($entityIdSet | Sort-Object)

    $entityData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $entityIds) {
        $enName = Get-LocalizedName $en @("entity.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("entity.minecraft.$id") $enName
        # falling_block 的语言键带 %s 占位符，这里补成完整名称
        if ($zhName.Contains('%s')) { $zhName = $zhName.Replace('%s', '方块') }
        if ($enName.Contains('%s')) { $enName = $enName.Replace('%s', 'Block') }
        $entityData.Add([ordered]@{ id = $id; name = $zhName; en = $enName })
    }

    # ---------- 生物 ----------
    # 生成蛋物品（如 zombie_spawn_egg）对应的实体
    $spawnEggSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($id in $itemIds) {
        if ($id -match '^(.+)_spawn_egg$') {
            [void]$spawnEggSet.Add($matches[1])
        }
    }

    # 实体类（如 net/minecraft/world/entity/animal/Cow.class）映射出的生物 id
    $classMobSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($name in $entryNames) {
        if ($name -notmatch '^net/minecraft/world/entity/(animal|monster|ambient|npc|boss)/.+\.class$') { continue }
        if ($name -like '*$*') { continue }
        $base = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($base -eq 'package-info') { continue }
        $id = Convert-CamelToSnake $base
        switch ($id) {
            'mushroom_cow' { $id = 'mooshroom' }
            'wither_boss' { $id = 'wither' }
        }
        # 末地水晶在 boss 包中，但不是生物
        if ($id -eq 'end_crystal') { continue }
        [void]$classMobSet.Add($id)
    }

    $mobIdSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($id in $spawnEggSet) {
        if ($entityIdSet.Contains($id)) { [void]$mobIdSet.Add($id) }
    }
    foreach ($id in $classMobSet) {
        if ($entityIdSet.Contains($id)) { [void]$mobIdSet.Add($id) }
    }
    $mobIds = @($mobIdSet | Sort-Object)

    $mobData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $mobIds) {
        $enName = Get-LocalizedName $en @("entity.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("entity.minecraft.$id") $enName
        $mobData.Add([ordered]@{
            id   = $id
            name = $zhName
            en   = $enName
            egg  = $spawnEggSet.Contains($id)
        })
    }

    # 生物也是实体类型，统一保留在“生物”类，避免与“实体”重复
    $entityData = @($entityData | Where-Object { -not $mobIdSet.Contains($_.id) })

    # ---------- 状态效果 ----------
    $effectIdSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($key in $zh.Keys) {
        if ($key -match '^effect\.minecraft\.([a-z0-9_]+)$') { [void]$effectIdSet.Add($matches[1]) }
    }
    foreach ($key in $en.Keys) {
        if ($key -match '^effect\.minecraft\.([a-z0-9_]+)$') { [void]$effectIdSet.Add($matches[1]) }
    }
    $effectIds = @($effectIdSet | Sort-Object)

    $effectData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $effectIds) {
        $enName = Get-LocalizedName $en @("effect.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("effect.minecraft.$id") $enName
        $effectData.Add([ordered]@{ id = $id; name = $zhName; en = $enName })
    }

    # ---------- 药水 ----------
    # 药水后缀与状态效果 id 不完全同名，只映射确实不同的几个
    $potionEffectAlias = @{
        'healing'   = 'instant_health'
        'harming'   = 'instant_damage'
        'leaping'   = 'jump_boost'
        'swiftness' = 'speed'
    }
    $potionKinds = @(
        [ordered]@{ prefix = 'item.minecraft.potion.effect.';          kind = 'normal';    kindName = '普通' },
        [ordered]@{ prefix = 'item.minecraft.splash_potion.effect.';   kind = 'splash';    kindName = '喷溅' },
        [ordered]@{ prefix = 'item.minecraft.lingering_potion.effect.'; kind = 'lingering'; kindName = '滞留' }
    )

    $allLangKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($key in $zh.Keys) { [void]$allLangKeys.Add($key) }
    foreach ($key in $en.Keys) { [void]$allLangKeys.Add($key) }

    $potionData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($kindInfo in $potionKinds) {
        $prefix = $kindInfo.prefix
        $effects = New-Object 'System.Collections.Generic.List[string]'
        foreach ($key in $allLangKeys) {
            if ($key.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
                $effects.Add($key.Substring($prefix.Length))
            }
        }
        foreach ($effect in @($effects | Sort-Object -Unique)) {
            $key = $prefix + $effect
            $enName = Get-LocalizedName $en @($key) $effect
            $zhName = Get-LocalizedName $zh @($key) $enName

            $effectId = $effect
            if ($potionEffectAlias.ContainsKey($effect)) {
                $effectId = $potionEffectAlias[$effect]
            }
            $effectEn = Get-LocalizedName $en @("effect.minecraft.$effectId") ''
            $effectZh = Get-LocalizedName $zh @("effect.minecraft.$effectId") $effectEn

            $potionData.Add([ordered]@{
                id          = $effect
                name        = $zhName
                en          = $enName
                kind        = $kindInfo.kind
                kind_name   = $kindInfo.kindName
                effect      = $effect
                effect_name = $effectZh
                effect_en   = $effectEn
            })
        }
    }
    # 三个药水基础物品（无具体效果）
    $basePotions = @(
        @{ id = 'potion'; key = 'item.minecraft.potion'; kind = 'normal'; kindName = '普通' },
        @{ id = 'splash_potion'; key = 'item.minecraft.splash_potion'; kind = 'splash'; kindName = '喷溅' },
        @{ id = 'lingering_potion'; key = 'item.minecraft.lingering_potion'; kind = 'lingering'; kindName = '滞留' }
    )
    foreach ($base in $basePotions) {
        $enName = Get-LocalizedName $en @($base.key) $base.id
        $zhName = Get-LocalizedName $zh @($base.key) $enName
        $potionData.Add([ordered]@{
            id          = $base.id
            name        = $zhName
            en          = $enName
            kind        = $base.kind
            kind_name   = $base.kindName
            effect      = ''
            effect_name = ''
            effect_en   = ''
        })
    }

    # ---------- 附魔 ----------
    $enchantIds = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $entryNames) {
        if ($name -match '^data/minecraft/enchantment/([^/]+)\.json$') {
            $enchantIds.Add($matches[1])
        }
    }
    $enchantIds = @($enchantIds | Sort-Object -Unique)

    $enchantData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $enchantIds) {
        $raw = Read-ZipText ("data/minecraft/enchantment/$id.json")
        $maxLevel = 1
        $weight = 1
        $anvilCost = 1
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $json = $raw | ConvertFrom-Json
            if ($null -ne $json.max_level) { $maxLevel = [int]$json.max_level }
            if ($null -ne $json.weight) { $weight = [int]$json.weight }
            if ($null -ne $json.anvil_cost) { $anvilCost = [int]$json.anvil_cost }
        }
        $enName = Get-LocalizedName $en @("enchantment.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("enchantment.minecraft.$id") $enName
        $enchantData.Add([ordered]@{
            id        = $id
            name      = $zhName
            en        = $enName
            max_level = $maxLevel
            weight    = $weight
            anvil     = $anvilCost
        })
    }

    # ---------- 生物群系 ----------
    $biomeIdSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($key in $zh.Keys) {
        if ($key -match '^biome\.minecraft\.([a-z0-9_]+)$') { [void]$biomeIdSet.Add($matches[1]) }
    }
    foreach ($key in $en.Keys) {
        if ($key -match '^biome\.minecraft\.([a-z0-9_]+)$') { [void]$biomeIdSet.Add($matches[1]) }
    }
    $biomeIds = @($biomeIdSet | Sort-Object)
    $biomeData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $biomeIds) {
        $enName = Get-LocalizedName $en @("biome.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("biome.minecraft.$id") $enName
        $biomeData.Add([ordered]@{ id = $id; name = $zhName; en = $enName })
    }

    # ---------- 画 ----------
    $paintingIds = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $entryNames) {
        if ($name -match '^data/minecraft/painting_variant/([^/]+)\.json$') {
            $paintingIds.Add($matches[1])
        }
    }
    $paintingIds = @($paintingIds | Sort-Object -Unique)

    $paintingData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $paintingIds) {
        $raw = Read-ZipText ("data/minecraft/painting_variant/$id.json")
        $width = 1
        $height = 1
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $json = $raw | ConvertFrom-Json
            if ($null -ne $json.width) { $width = [int]$json.width }
            if ($null -ne $json.height) { $height = [int]$json.height }
        }
        $enName = Get-LocalizedName $en @("painting.minecraft.$id.title") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("painting.minecraft.$id.title") $enName
        $author = Get-LocalizedName $zh @("painting.minecraft.$id.author") ''
        $paintingData.Add([ordered]@{
            id     = $id
            name   = $zhName
            en     = $enName
            author = $author
            width  = $width
            height = $height
        })
    }

    # ---------- 唱片 ----------
    $songIds = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in $entryNames) {
        if ($name -match '^data/minecraft/jukebox_song/([^/]+)\.json$') {
            $songIds.Add($matches[1])
        }
    }
    $songIds = @($songIds | Sort-Object -Unique)

    $songData = New-Object 'System.Collections.Generic.List[object]'
    foreach ($id in $songIds) {
        $raw = Read-ZipText ("data/minecraft/jukebox_song/$id.json")
        $seconds = 0
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $json = $raw | ConvertFrom-Json
            if ($null -ne $json.length_in_seconds) {
                $seconds = [int][math]::Round([double]$json.length_in_seconds)
            }
        }
        $enName = Get-LocalizedName $en @("jukebox_song.minecraft.$id") (Get-PrettyId $id)
        $zhName = Get-LocalizedName $zh @("jukebox_song.minecraft.$id") $enName
        $songData.Add([ordered]@{
            id      = $id
            name    = $zhName
            en      = $enName
            seconds = $seconds
        })
    }

    # ---------- 输出 ----------
    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    }

    $blockGroupSet = @{}
    foreach ($entry in $blockData) {
        if ($entry.group) { $blockGroupSet[$entry.group] = $true }
    }
    $blockGroups = @($groupOrder | Where-Object { $blockGroupSet.ContainsKey($_) })
    foreach ($group in $blockGroupSet.Keys) {
        if ($blockGroups -notcontains $group) { $blockGroups += $group }
    }

    $itemGroupSet = @{}
    foreach ($entry in $itemData) {
        if ($entry.group) { $itemGroupSet[$entry.group] = $true }
    }
    $itemGroups = @($groupOrder | Where-Object { $itemGroupSet.ContainsKey($_) })
    foreach ($group in $itemGroupSet.Keys) {
        if ($itemGroups -notcontains $group) { $itemGroups += $group }
    }

    $categories = @(
        [ordered]@{ key = 'blocks';      title = '方块';     file = 'js/mcdata/blocks.js';      desc = '全部方块（方块物品保留在此类）';        count = $blockData.Count; withIcons = $true; groups = $blockGroups },
        [ordered]@{ key = 'items';       title = '物品';     file = 'js/mcdata/items.js';       desc = '非方块物品（方块物品归入方块类）';      count = $itemData.Count; withIcons = $true; groups = $itemGroups },
        [ordered]@{ key = 'entities';    title = '实体';     file = 'js/mcdata/entities.js';    desc = '非生物实体（生物归入生物类）';          count = $entityData.Count },
        [ordered]@{ key = 'mobs';        title = '生物';     file = 'js/mcdata/mobs.js';        desc = '全部生物实体';                          count = $mobData.Count },
        [ordered]@{ key = 'potions';     title = '药水';     file = 'js/mcdata/potions.js';     desc = '普通、喷溅、滞留药水';                  count = $potionData.Count },
        [ordered]@{ key = 'enchantments'; title = '附魔书';  file = 'js/mcdata/enchantments.js'; desc = '数据包中的全部附魔';                   count = $enchantData.Count },
        [ordered]@{ key = 'effects';     title = '状态效果'; file = 'js/mcdata/effects.js';     desc = '全部状态效果';                          count = $effectData.Count },
        [ordered]@{ key = 'biomes';      title = '生物群系'; file = 'js/mcdata/biomes.js';      desc = '全部生物群系';                          count = $biomeData.Count },
        [ordered]@{ key = 'paintings';   title = '画';       file = 'js/mcdata/paintings.js';   desc = '画的标题、作者与尺寸';                  count = $paintingData.Count },
        [ordered]@{ key = 'jukebox';     title = '唱片';     file = 'js/mcdata/jukebox.js';     desc = '唱片音乐与时长';                        count = $songData.Count }
    )

    $sourceNote = "从本地 Minecraft $Version 客户端生成，请勿手动编辑。重新生成：powershell -ExecutionPolicy Bypass -File scripts\extract-mc-data.ps1"
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    function Write-JsFile([string]$FileName, [string]$Content) {
        $path = Join-Path $OutDir $FileName
        [System.IO.File]::WriteAllText($path, $Content, $utf8)
    }

    $dataSets = [ordered]@{}
    $dataSets['blocks'] = $blockData.ToArray()
    $dataSets['items'] = $itemData.ToArray()
    $dataSets['entities'] = [object[]]$entityData
    $dataSets['mobs'] = $mobData.ToArray()
    $dataSets['potions'] = $potionData.ToArray()
    $dataSets['enchantments'] = $enchantData.ToArray()
    $dataSets['effects'] = $effectData.ToArray()
    $dataSets['biomes'] = $biomeData.ToArray()
    $dataSets['paintings'] = $paintingData.ToArray()
    $dataSets['jukebox'] = $songData.ToArray()

    foreach ($key in $dataSets.Keys) {
        $json = ConvertTo-Json -InputObject $dataSets[$key] -Depth 6
        $content = "/* $sourceNote */`r`n" +
                   "window.MC_DATA = window.MC_DATA || {};`r`n" +
                   "window.MC_DATA.$key = $json;`r`n"
        Write-JsFile ($key + '.js') $content
    }

    $manifestJson = ConvertTo-Json -InputObject $categories -Depth 5
    $manifestContent = "/* $sourceNote */`r`n" +
                       "window.MC_DATA = window.MC_DATA || {};`r`n" +
                       "window.MC_DATA.manifest = $manifestJson;`r`n"
    Write-JsFile 'manifest.js' $manifestContent

    Write-Host "数据已生成：$OutDir"
    foreach ($category in $categories) {
        Write-Host ('  {0,-8} {1,6}' -f $category.title, $category.count)
    }
    Write-Host ("图标：方块 {0}/{1}，物品 {2}/{3}，去重文件 {4} 个（{5}）" -f $blockIconCount, $blockData.Count, $itemIconCount, $itemData.Count, $iconHashSeen.Count, $IconDir)
}
finally {
    $zip.Dispose()
}
