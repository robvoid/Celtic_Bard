-- 凯尔特诗人 v5.0：EEex 事件驱动版
-- 取代 lib/script.tpa 里 6 只观察者鸟（90 个 TriggerOverride 块）+ 2 个 baldur 脚本补丁。
-- 语法约束：必须同时能在 Lua 5.2.4 与 LuaJIT 2.1(5.1) 下运行 —— 不用 goto / 整除 / 位运算 / table.unpack。

-- 没有用 InfinityLoader.exe 启动时 EEex 不活动，直接退出
if EEex_Active == false then return end

-- 调试开关：消息栏打 [C4CB] 面包屑
C4CB_DEBUG = false

local function Dbg(msg)
	if not C4CB_DEBUG then return end
	local line = "[C4CB] " .. tostring(msg)
	if Infinity_DisplayString then pcall(Infinity_DisplayString, line) end
	pcall(print, line)
end

-- ---------------------------------------------------------------------------
-- 常量
-- ---------------------------------------------------------------------------

-- CLAB 1 级写入（lib/add_kits.tpa 的 c4cbVer），兼作 "这是不是凯尔特诗人" 的判定
local KIT_VAR = "c4CelticBardVer"
-- 选择器法术里的老变量：2 = 已升级到 HLA 版（y），其余按低级版（x）处理。
-- 沿用旧名，老存档无需迁移。
local SONG_VAR = {
	{ ["type"] = "a", ["var"] = "c4CelticBard_SpecialSong_a", ["minLevel"] = 1 },
	{ ["type"] = "b", ["var"] = "c4CelticBard_SpecialSong_b", ["minLevel"] = 8 },
	{ ["type"] = "c", ["var"] = "c4CelticBard_SpecialSong_c", ["minLevel"] = 16 },
}
local SPECIAL = "c4CelticBard_Special"   -- 1 = 正在唱心灵颂唱
local WEAK = "c4CelticBard_Weak"         -- 1 = 疲劳中
-- v4.1 的旧效果只清一次。每次读档/换图都清的话，唱完存档再读档就能把排队的
-- 疲劳效果一起清掉，等于免费省掉疲劳（切换地图同理）。
local PURGED = "c4CelticBard_Purged"

-- 戒指档位（opcode 143 写 RING_LEFT = SLOTS.IDS 7）
local RING_LEVELS = { 1, 8, 16, 24, 32 }

-- 正在 Sync 中（Give/Take 会重新进入引擎，防重入）
local busy = false

-- ---------------------------------------------------------------------------
-- 小工具
-- ---------------------------------------------------------------------------

local function GetInt(sp, name)
	return sp:getLocalInt(name) or 0
end

local function SetInt(sp, name, value)
	sp:setLocalInt(name, value)
end

local function IsBard(sp)
	return GetInt(sp, KIT_VAR) > 0
end

-- STATS.IDS: 34 = LEVEL（单职业诗人就是本职等级）
local function GetLevel(sp)
	return sp:getStat(34) or 1
end

local function RingTier(level)
	local tier = 1
	for i = 1, #RING_LEVELS do
		if level >= RING_LEVELS[i] then tier = i end
	end
	return tier
end

local function HasSpell(sp, res)
	for _, _, known in sp:getKnownInnateSpellsIterator() do
		if known == res then return true end
	end
	return false
end

-- 直接给/收 innate 能力（171 / 172）
local function Give(sp, res)
	pcall(EEex_GameObject_ApplyEffect, sp, { effectID = 171, targetType = 1, res = res })
end

local function Take(sp, res)
	pcall(EEex_GameObject_ApplyEffect, sp, { effectID = 172, targetType = 1, res = res })
end

-- 即时施法（146 Type=2），不打断当前动作
local function Cast(sp, res)
	pcall(EEex_GameObject_ApplyEffect, sp, {
		effectID = 146, targetType = 1, res = res,
		effectAmount = 0, dwFlags = 2, durationType = 0, duration = 0,
	})
end

-- 通用：给 "resource" 型 opcode 用（321 按资源名移除效果）
local function ApplyRes(sp, opcode, res)
	pcall(EEex_GameObject_ApplyEffect, sp, {
		effectID = opcode, targetType = 1, res = res,
		durationType = 0, duration = 0,
	})
end

-- ---------------------------------------------------------------------------
-- 对账：只在读档 / 换图 / 技能列表变化时跑
-- ---------------------------------------------------------------------------

local function SyncSong(sp, entry)
	local ySel = "c4cbs" .. entry["type"] .. "y_"
	local xSel = "c4cbs" .. entry["type"] .. "x_"
	local upgraded = GetInt(sp, entry["var"]) >= 2

	if upgraded then
		if not HasSpell(sp, ySel) then
			Dbg("give " .. ySel)
			Give(sp, ySel)
		end
		if HasSpell(sp, xSel) then
			Dbg("take " .. xSel)
			Take(sp, xSel)
		end
	else
		if not HasSpell(sp, xSel) and GetLevel(sp) >= entry["minLevel"] then
			Dbg("give " .. xSel)
			Give(sp, xSel)
		end
	end
end

-- v4.1 留下的"永久 177 → 187 写变量"效果：每 tick 重写同一个局部变量，
-- 会把新版 Lua 写的值冲掉（例如 SpecialSong_? 一直被打回 1）。
-- 只在第一次读档时清（PURGED 标记），之后不再清。
-- 注意不要动 c4cbwek0：它同时是"疲劳自然结束"的延迟 146 资源名。
local LEGACY_VAR_EFFECTS = {
	"c4cbsax", "c4cbsbx", "c4cbscx",
	"c4cbsay", "c4cbsby", "c4cbscy",
	"c4cbspe0", "c4cbspe1",
	"c4cbaen0", "c4cbaen1",
	"c4cbwek1",
}

-- 同一批旧写入者再按「施放它的法术名」清一遍：321 的 resource 是按 EFF 名还是按
-- 施法来源匹配，IESDP 的措辞两种读法都成立，两套一起发，命中哪套都能清掉。
-- 不含 c4cbwek0（延迟疲劳结束的资源名）与 c4cbwekx/y（清掉会让疲劳不再自然结束）。
-- 按选择器法术名清掉 171 时，后面的 SyncSong 会立刻补发回来。
local LEGACY_VAR_SPELLS = {
	"c4cbsax_", "c4cbsbx_", "c4cbscx_",
	"c4cbsay_", "c4cbsby_", "c4cbscy_",
}

local function PurgeLegacy(sp)
	for _, res in ipairs(LEGACY_VAR_EFFECTS) do
		ApplyRes(sp, 321, res)
	end
	for _, res in ipairs(LEGACY_VAR_SPELLS) do
		ApplyRes(sp, 321, res)
	end
end

local function Sync(sp)
	if busy or not sp or not IsBard(sp) then return end
	busy = true

	local ok, err = pcall(function()
		if GetInt(sp, PURGED) ~= 1 then
			PurgeLegacy(sp)
			SetInt(sp, PURGED, 1)
		end

		-- 戒指：档位由等级决定；用"武器选择器还在不在"判断发过没有（不再看装备位，
		-- 避免把玩家放进左戒位的戒指顶掉）
		local tier = RingTier(GetLevel(sp))
		if not HasSpell(sp, "c4cbcsw" .. tier) then
			Dbg("ring " .. tier)
			Cast(sp, "c4cbrin" .. tier)
		end

		for _, entry in ipairs(SONG_VAR) do
			SyncSong(sp, entry)
		end
	end)

	busy = false
	if not ok then Dbg(err) end
end

-- ---------------------------------------------------------------------------
-- 402 回调
-- ---------------------------------------------------------------------------

-- 高等凯尔特战歌（HLA 选取时 AP_ 施法）：如果正在唱心灵颂唱 → 立刻终止并疲劳
function C4CBHLS(op402, sprite)
	if not sprite or not IsBard(sprite) then return end
	if GetInt(sprite, SPECIAL) == 1 then
		Dbg("hla overrides special song")
		Cast(sprite, "c4cbwekx")
		SetInt(sprite, SPECIAL, 0)
	end
end

-- 心灵颂唱选择器：标记录歌状态
function C4CBSPE(op402, sprite)
	if not sprite then return end
	SetInt(sprite, SPECIAL, 1)
end

-- 疲劳开始：清颂唱标记、置疲劳标记
function C4CBWEA(op402, sprite)
	if not sprite then return end
	SetInt(sprite, SPECIAL, 0)
	SetInt(sprite, WEAK, 1)
end

-- 疲劳结束（自然结束或休息）：清疲劳标记，按档位补回选择器
function C4CBFAT(op402, sprite)
	if not sprite then return end
	SetInt(sprite, WEAK, 0)
	-- 休息走的就是这条路：歌唱到一半被休息打断，颂唱标记也要一起清
	SetInt(sprite, SPECIAL, 0)
	if IsBard(sprite) then
		for _, entry in ipairs(SONG_VAR) do
			SyncSong(sprite, entry)
		end
	end
end

-- 升到 HLA 版（c4cbs?y 被选取时 AP_ 施法）：记档位，换发选择器
-- parameter1 = 1/2/3 对应 a/b/c（由 lib/skills.tpa 写入 tra_type）
function C4CBUPG(op402, sprite)
	if not sprite or not op402 then return end
	local index = op402.m_effectAmount or 0
	local entry = SONG_VAR[index]
	if not entry then return end
	SetInt(sprite, entry["var"], 2)
	SyncSong(sprite, entry)
end

-- ---------------------------------------------------------------------------
-- 监听器
-- ---------------------------------------------------------------------------

-- 读档 / 换图：每个精灵效果列表反序列化之后
if EEex_Sprite_AddLoadedListener then
	pcall(EEex_Sprite_AddLoadedListener, function(sprite)
		if IsBard(sprite) then Sync(sprite) end
	end)
end

-- 技能增删不在这里挂：CGameSprite::CheckQuickLists() 内部增删能力有风险，
-- 升级/HLA 路径已由 CLAB（GA_/AP_）与 402 覆盖，漏掉的由读档对账补。

-- 休息（hook 在 CGameSprite::Rest() 之后）：清除疲劳
-- Weak==1：疲劳中；Special==1：歌唱到一半，延迟的疲劳还在排队（醒来才发作）——
-- 这两种情况都要 cast wek0 收尾（它清延迟疲劳 + 解除封印 + 402 补回选择器）。
if EEex_Sprite_AddQuickListCountsResetListener then
	pcall(EEex_Sprite_AddQuickListCountsResetListener, function(sprite)
		for i = 0, 5 do
			local member = EEex_Sprite_GetInPortrait(i)
			if member and IsBard(member)
				and (GetInt(member, WEAK) == 1 or GetInt(member, SPECIAL) == 1) then
				Dbg("rest clears fatigue")
				Cast(member, "c4cbwek0")
			end
		end
	end)
end