-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Copyright (c) 2022-2026 Thomas Floeren

local _, A = ...
local db, dbc = A.db, A.dbc

--[[===========================================================================
	API
===========================================================================]]--

local C_PetJournal_PetIsFavorite = _G.C_PetJournal.PetIsFavorite
local C_PetJournal_SetFavorite = _G.C_PetJournal.SetFavorite
local C_PetJournal_GetPetInfoByIndex = _G.C_PetJournal.GetPetInfoByIndex

local C_PetJournal_SummonPetByGUID  = _G.C_PetJournal.SummonPetByGUID
local C_PetJournal_GetSummonedPetGUID = _G.C_PetJournal.GetSummonedPetGUID
local C_PetJournal_GetPetInfoByPetID = _G.C_PetJournal.GetPetInfoByPetID
local C_PetJournal_GetPetInfoBySpeciesID = _G.C_PetJournal.GetPetInfoBySpeciesID
local C_PetJournal_FindPetIDByName = _G.C_PetJournal.FindPetIDByName
local C_PetJournal_GetBattlePetLink = _G.C_PetJournal.GetBattlePetLink
local C_PetJournal_GetOwnedBattlePetString = _G.C_PetJournal.GetOwnedBattlePetString
local C_PetJournal_GetPetSummonInfo = _G.C_PetJournal.GetPetSummonInfo
local C_Map_GetBestMapForUnit = _G.C_Map.GetBestMapForUnit
local C_UnitAuras_GetPlayerAuraBySpellID = _G.C_UnitAuras.GetPlayerAuraBySpellID
local InCombatLockdown = _G.InCombatLockdown
local IsFlying = _G.IsFlying
local IsFalling = _G.IsFalling
local IsMounted = _G.IsMounted
local UnitOnTaxi = _G.UnitOnTaxi
local UnitHasVehicleUI = _G.UnitHasVehicleUI
local IsPossessBarVisible = _G.IsPossessBarVisible
local UnitIsGhost = _G.UnitIsGhost
local UnitIsBattlePet = _G.UnitIsBattlePet
local GetInstanceInfo = _G.GetInstanceInfo
local IsInInstance = _G.IsInInstance
local IsStealthed = _G.IsStealthed
-- local UnitIsControlling = _G.UnitIsControlling
local UnitChannelInfo = _G.UnitChannelInfo
local C_PlayerInfo_GetGlidingInfo = C_PlayerInfo.GetGlidingInfo
local time = _G.time

local debugprint = A.debugprint

local IS_FOREVER, IS_RETAIL do
	local i = select(4, GetBuildInfo())
	IS_FOREVER = i >= 16000 and i < 20000
	IS_RETAIL = i > 100000
end

--[[===========================================================================
	Some Variables/Constants/Flags
===========================================================================]]--

A.pool_initialized = false
--[[ This prevents the "wrong" active pet from being saved. We get a "wrong" pet
mainly after login, if the game summons the last active pet on this toon,
instead of the last saved pet in our DB (which can be the last active pet of the
alt we just logged out). Also when slotting a pet into a team in the Pet Journal
(slot#1 gets force-summoned). Caution, to not lock out manually summoned pets
from being saved.
]]
A.pet_verified = false
A.in_battlesleep = false
-- Last time AutoRestore() was called.
local time_restore_pet = 0
-- local time_save_pet = 0 -- What did we use this for? Debugging?
local time_pool_msg = 0
-- local time_transitioncheck = 0 -- What did we use this for? Debugging?
local msg_onlyfavisactive_alreadydisplayed = false
local time_responded_to_summoning_event = 0
local throttle_min = 3
local throttle = 0 --  throttle_min * 2
-- local throttle_reason
local savedpet_is_summonable = true
local excluded_species = {
-- Pet is vendor and the vendor ability goes on CD when summoned;
-- never summon these, as the user might need it later in an instance to sell junk.
	280, -- Guild Page, Alliance
	281, -- Guild Page, Horde
	282, -- Guild Herald, Alliance
	283, -- Guild Herald, Horde
-- Pet is vendor/bank/mail, if the char has the Pony Bridle achievement (ID 3736);
-- but it should be safe, because the CD starts only after activating the ability via gossip.
-- 	214, -- Argent Squire (Alliance)
-- 	216, -- Argent Gruntling (Horde)
-- Self-despawns outside Winter Veil event; makes no sense to summon these.
-- Checking for Winter Veil all the time would be an ugly overhead for the little gain.
	1349, -- Rotten Little Helper
	117, -- Tiny Snowman
	119, -- Father Winter's Helper
	120, -- Winter's Little Helper
-- Pocopoc is special: he cannot be summoned in Zereth Mortis (1970).
-- See the extra checks in is_excluded_by_species() and transitioncheck().
	3247, -- Pocopoc

-- Dummy ID for debugging. Keep this commented out!
-- 	2403, -- Abyssal Eel
}

-- https://warcraft.wiki.gg/wiki/DifficultyID
-- https://warcraft.wiki.gg/wiki/Structure_DifficultyInfo
local nopet_instance_difficulties = {
	[8] = true, -- Mythic keystone; isChallengeMode
-- 	[23] = true, -- Mythic dung
-- 	[2] = true, -- Heroic dung
	[16] = true, -- Mythic raid
	[15] = true, -- Heroic raid
}
-- https://warcraft.wiki.gg/wiki/API:IsInInstance
local nopet_instance_types = {
	['arena'] = true, -- PvP arena
-- 	['pvp'] = true, -- PvP battleground
-- 	['raid'] = true, -- PvE raid
}

A.in_nopet_instance = nil

-- Debug
A.time_summonspell = 0

--[[---------------------------------------------------------------------------
	Summoning prevention
---------------------------------------------------------------------------]]--

-- Besides combat lockdown, this is the only test we use with manual summoning
local function is_inair()
	return IsFlying() or IsFalling() or UnitOnTaxi 'player'
end

-- Other possibility: UnitPowerBarID('player') == 631
local function is_skyride_mounted()
	return select(2, C_PlayerInfo_GetGlidingInfo())
end


local function nopet_instance()
	local _, type, diff_id = GetInstanceInfo()
	debugprint('‹nopet_instance()›: type:', type, '; difficulty ID:', diff_id)
	if type == 'none' or diff_id == 0 or db.instanceMode == 0 then return false end
	if
		db.instanceMode == 2
		or db.instanceMode == 1
			and (nopet_instance_difficulties[diff_id] or nopet_instance_types[type])
	then
		return true
	end
end

-- To test against if pet-on-back aura is found (AFAIK, only Daisy)
local function saved_pet_is_backpet()
	local backpet = 2780 -- Daisy
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	return A.id_to_species(this_db.recentPets[1]) == backpet
end

-- To test against if pet-on-shoulder aura is found
local function saved_pet_is_shoulderpet()
	local shoulderpets = { 2526, 1997, 2185 } -- Feathers, Crackers, Cap'n Crackers
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	for _, species in ipairs(shoulderpets) do
		if A.id_to_species(this_db.recentPets[1]) == species then return true end
	end
end

-- To be called from autoaction (and - testwise- from transitioncheck)
local function stop_auto_summon(now, reset_throttle)
	now = now or time()
	throttle = max(throttle, throttle_min)

	-- Base/existing throttle

	if not reset_throttle then
		if now - time_responded_to_summoning_event < throttle then
			debugprint('‹stop_auto_summon()›: existing throttle (', throttle, ') stopped summoning')
			return true
		end
		-- debugprint('‹stop_auto_summon()›: existing throttle (', throttle, ') expired; doing checks')
	else
		debugprint('‹stop_auto_summon()›: existing throttle (', throttle, ') RESET; doing checks')
	end

	time_responded_to_summoning_event, throttle = now, 0

	-- Prevent summoning and add extra throttle
	-- TODO: Make some of these throttles event-toggled:
	-- AT least for these we can make use of an enabler and disabler event:
	-- Combat: PLAYER_IN_COMBAT_CHANGED
	-- Forever-mounted: PLAYER_MOUNT_DISPLAY_CHANGED
	-- But test if the events behave the same in Forever!

	-- throttle_reason = nil
	-- Forever seems to not allow summoning while mounted for any pet
	-- https://github.com/tflo/PetWalker/issues/38
	if IS_FOREVER and IsMounted() then
		throttle = 5 -- throttle_reason = 'forevermounted'
		debugprint 'We are mounted and in Forever!'
	-- Impossible to summon in flight, but this prevents wrong 'restored' messages
	elseif is_inair() then
		throttle = 5 -- throttle_reason = 'inair'
		debugprint 'We are in the air!'
	elseif InCombatLockdown()
		or not db.drSummoning and is_skyride_mounted()
		or IsStealthed() -- Includes Hunter Camouflage
		or C_UnitAuras_GetPlayerAuraBySpellID(32612) -- Mage: Invisibility
		or C_UnitAuras_GetPlayerAuraBySpellID(110960) -- Mage: Greater Invisibility
		or C_UnitAuras_GetPlayerAuraBySpellID(131347) -- DH: Gliding -- Prolly not needed, should be caught by IsFlying() (?)
-- 		or C_UnitAuras_GetPlayerAuraBySpellID(5384) -- Hunter: Feign Death (only useful if we use a different event than PLAYER_STARTED_MOVING)
		-- *Any* channeling. Also prevents interrupting a Fishing channel that was started while still mounted.
		or UnitChannelInfo 'player' -- Cata/Classic: `ChannelInfo()`
	then
		throttle = 10
	elseif UnitIsGhost 'player'
		-- Still needed? Why did we add this? Maybe covered by the newly added `HasVehicleActionBar()`?
		or UnitHasVehicleUI 'player'
		-- Controller toys etc. and some quests; coincides sometimes with `HasVehicleActionBar()` (not in case of aura 212754!)
		or IsPossessBarVisible()
		 -- Quest 'The Hole Deal' (84142) and 'Boomball' (85263) in TWW Undermine zone; possibly more, who knows.
		 -- Also Mr. Delver in the Sidestreet delve.
		or HasVehicleActionBar()
		-- This is the only one that is true when we have the D.R.I.V.E. UI.
		-- But so far there aren't any conflicts. Let's see if users report some.
		-- or HasOverrideActionBar()

		-- Potentially useful (1): `CanExitVehicle()`, `UnitInVehicle 'player'`

		-- Potentially useful (2); this is the 1-button bar with the ExtraActionButton.
		-- This would cover things like the aura 467865 (Sunrise Sudser), used in WQ 85390 in Undermine. (This particular aura
		-- gives the player a sort of channeling, but not really, though it does get interrupted by pet summoning.) However,
		-- this is not critical because – unlike the above vehicle-like stuff – the ExtraActionBar usually does not force-dismiss
		-- the pet, so it is unlikely that it triggers a pet summoning by PW. And if it really does, the user can simply click
		-- the ExtraActionButton again.
		-- If we use this, we would also disable PW in many situations where it is absolutely not necessary (and not desirable).
		-- HasExtraActionBar()

		-- Note: The action bar modification by Skyriding is a so called Bonus Bar.

		-- Daisy pet as backpack (/beckon). Disappears when Daisy is summoned.
		or C_UnitAuras_GetPlayerAuraBySpellID(311796) and saved_pet_is_backpet() -- Daisy
		-- Pets on shoulder (/whistle). Disappears when any of the "shoulder pets" is summoned.
		or C_UnitAuras_GetPlayerAuraBySpellID(302954) and saved_pet_is_shoulderpet() -- Feathers
		or C_UnitAuras_GetPlayerAuraBySpellID(232871) and saved_pet_is_shoulderpet() -- Crackers
		or C_UnitAuras_GetPlayerAuraBySpellID(286268) and saved_pet_is_shoulderpet() -- Cap'n Crackers

		-- Game events
		or C_UnitAuras_GetPlayerAuraBySpellID(312993) -- Carrying Forbidden Tomes (Scrivener Lenua event, Revendreth)
		or C_UnitAuras_GetPlayerAuraBySpellID(43880) -- Ramstein's Swift Work Ram (Brewfest daily; important bc the quest cannot be restarted if messed up)
		or C_UnitAuras_GetPlayerAuraBySpellID(43883) -- Rental Racing Ram (Brewfest daily)
	then
		throttle = 40
	end
	if throttle > 0 then
		debugprint('‹stop_auto_summon()›: new throttle:', throttle)
		return true
	end

end

-- For a manual action, we don't want all the checks from `stop_auto_summon` or a throttle.
-- Combat check is needed though to not generate errors.
local function stop_manual_summon()
	if InCombatLockdown() or is_inair() then
		A.msg_manual_summon_stopped()
		return true
	end
end

--[[---------------------------------------------------------------------------
	Unsummonable pets (faction-locked pets)
---------------------------------------------------------------------------]]--

--[[ This can happen when…
- Restore: Logging in to other-faction alt and the saved pet is locked to the previous toon's faction.
- Random summon: A faction-locked pet that is not detectable as such (Blizz bug, see below) gets selected from the pool.
]]

local unsummonable_species
local player_faction = UnitFactionGroup 'player'

-- Add only pets here that are bugged, i.e. not detected as unsummonable by `GetPetSummonInfo`.
if player_faction == 'Alliance' then
	unsummonable_species = {
		[2777] = true, -- Gillvanas
		[342] = true, -- Festival Lantern
		[332] = true, -- Horde Balloon
	}
else
	unsummonable_species = {
		[2778] = true, -- Finduin
		[341] = true, -- Lunar Lantern
		[331] = true, -- Alliance Balloon
	}
end

local EnumPetJournalError = _G.Enum.PetJournalError
-- Couldn't find a Blizz constant for the string
-- This should match the output of C_PetJournal.GetPetSummonInfo for Enum.PetJournalError.InvalidFaction (3).
local ERROR_TEXT_WRONG_PET_FACTION = 'You are not the right faction for this companion.'

local function is_pet_summonable(guid)
	local is_summonable, error_num, error_text
	local species_id = A.id_to_species(guid)
	if species_id and unsummonable_species[species_id] then
		is_summonable, error_num, error_text = false, EnumPetJournalError.InvalidFaction, ERROR_TEXT_WRONG_PET_FACTION
	else
		is_summonable, error_num, error_text = C_PetJournal_GetPetSummonInfo(guid)
	end
	if not is_summonable then
		return false, error_num, error_text
	end
	return true
end

--[[
TODO: Rework this function:
- Since implementation of history we can have more than one "previous" pets
- A nil at index 2 will stop the iteration! --> done
See https://github.com/tflo/PetWalker/issues/28
]]
local function rotating_char_favorites()
	return db.favsOnly and dbc.charFavsEnabled and db.newPetTimer > 0
end

function A.saved_pet_summonability_check() --- After login
	-- The first transition below checks this character's pet. Never copy a
	-- global recent into an empty character history while rotating favorites.
	if rotating_char_favorites() then return end
	local priorities, perchar = {}, nil

	if dbc.charFavsEnabled then
		perchar = true
		priorities = {
			dbc.recentPets[1],
			dbc.recentPets[2],
			db.recentPets[1],
			db.recentPets[2]
		}
	else
		priorities = {
			db.recentPets[1],
			db.recentPets[2],
			dbc.recentPets[1],
			dbc.recentPets[2],
		}
	end

	for i, guid in pairs(priorities) do
		if guid then
			local is_summonable, error_num, error_text = is_pet_summonable(guid)
			if i == 1 then
				if is_summonable then return end
				A.msg_saved_pet_unsummonable(error_text, error_num)
			else
				if is_summonable then
					if perchar then
						dbc.recentPets[1] = guid
					else
						db.recentPets[1] = guid
					end
					return
				end
			end
		elseif i == 1 then
			return
		end
	end
	A.msg_previous_pet_unsummonable()
	savedpet_is_summonable = false
end

--[[===========================================================================
	Main actions
===========================================================================]]--

--[[ To be used only in func initialize_pool and is_excluded_by_id ]]
local function is_excluded_by_species(spec)
	for _, e in ipairs(excluded_species) do
		if e == spec then
			if e ~= 3247 or A.current_zone == 1970 then -- Pocopoc
				return true
			end
		end
	end
	return false
end

--[[ To be used only in func new_pet and save_pet ]]
local function is_excluded_by_id(id)
	local species_id = C_PetJournal_GetPetInfoByPetID(id)
	return is_excluded_by_species(species_id)
end

--[[---------------------------------------------------------------------------
	Auto action
	The main function that runs when player started moving. It decides whether to
	restore a lost pet, or summon a new one (if the timer is set and due).
---------------------------------------------------------------------------]]--

function A.autoaction(reset_throttle)
	local now = time()
	if stop_auto_summon(now, reset_throttle) then return end
	if db.newPetTimer ~= 0 then
		if A.remaining_timer(now) == 0 then
			A.debugprint_pet '‹autoaction()› calls ‹new_pet()›'
			A.new_pet(now, false)
			return
		end
	end
	-- TODO: Could we not simply check against the saved db pet, and restore if it isn't correct or missing?
	if not A.pet_verified then
		A.debugprint_pet '‹autoaction()› calls ‹transitioncheck()›, pet not verified'
		A.transitioncheck(true)
		return
	end
	local actpet = C_PetJournal_GetSummonedPetGUID()
	if not actpet then
		A.debugprint_pet '‹autoaction()› calls ‹restore_pet()›'
		A.restore_pet()
	end
end

--[[---------------------------------------------------------------------------
	Restore pet
---------------------------------------------------------------------------]]--

function A.restore_pet()
	local now = time()
	local savedpet
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	savedpet = this_db.recentPets[1]
	if not savedpet and rotating_char_favorites() then
		-- Blizzard's random fallback ignores per-character favorites.
		return A.new_pet(now, false)
	end
	time_restore_pet = now
	if savedpet then
		debugprint '‹restore_pet()› restored saved pet'
		A.set_sum_msg_to_restore_pet(savedpet)
		A.pet_restored = true
		A.summon_pet(savedpet, false)
	else
		debugprint '‹restore_pet()› COULD NOT FIND SAVED PET. Summoning new pet via Blizz ‹SummonRandomPet()›'
		A.msg_no_saved_pet()
		-- Do not use `new_pet()` as fallback, since it isn't guaranteed that the user has a valid pool.
		-- (e.g. set to char favs and no char favs defined)
		-- `false` to summon any, `true` for favorites.
		C_PetJournal.SummonRandomPet(false)
	end
end

--[[---------------------------------------------------------------------------
	New pet - timer is due, or via command/key
---------------------------------------------------------------------------]]--

function A.new_pet(the_time, manually_called)
	if manually_called and stop_manual_summon() then return end
	debugprint('‹new_pet()› called; manually:', manually_called)
	local now = the_time or time()
	if now - A.time_newpet_success < 1.5 then return end
	local actpet = C_PetJournal_GetSummonedPetGUID()
	-- TODO: if not manually_called, should we also prevent Argent Squire from being replaced?
	-- See line 77; not really urgent, since the user simply can avoid moving, and additionally
	-- the bank/mail of Argent Squire does not restart the CD when closed.
	if actpet and is_excluded_by_id(actpet) then
		debugprint '‹new_pet()›: ‹actpet› is excluded'
		return
	end
	if not A.pool_initialized then
		debugprint '‹new_pet()› calls ‹initialize_pool()›'
		A.initialize_pool()
	end

	local pool = A.pet_pool
		or random() <= db.favsProbability and A.pet_pool_favs
		or A.pet_pool_other
		or {}

	local npool = #pool
	local newpet
	if npool == 0 then
		if now - time_pool_msg > 90 then
			A.msg_low_petpool(npool)
			time_pool_msg = now
		end
		-- We are intentionally no longer summoning a fallback pet here.
		-- See the loop issue https://github.com/tflo/PetWalker/issues/20.
		-- Also, it may just confuse the user if we show the "low pet pool" warning and in the same moment
		-- summon a new (and unrelated) pet. The next auto-summon trigger will restore the saved pet anyway.
		debugprint '‹new_pet()›: zero pet pool, warning msg on cooldown'
	else
		if npool == 1 then
			newpet = pool[1]
			if actpet == newpet then
				if not msg_onlyfavisactive_alreadydisplayed or manually_called then
					A.msg_onlyfavisactive(actpet)
					msg_onlyfavisactive_alreadydisplayed = true
				end
				return
			end
		else
			repeat
				newpet = pool[random(npool)]
			until actpet ~= newpet
		end
		A.set_sum_msg_to_newpet(newpet, pool, npool)
		A.summon_pet(newpet, true)
		A.pool = pool
	end
end

--[[---------------------------------------------------------------------------
	Summon previous
---------------------------------------------------------------------------]]--

function A.previous_pet()
	if stop_manual_summon() then return end
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	if #this_db.recentPets > 1 then
		-- Rotate: move current (1) to end; don't do if current is excluded, as it isn't in the table.
		-- Also if no pet is out for whatever reason, we want idx1, not idx2.
		local current = C_PetJournal_GetSummonedPetGUID()
		if current and not is_excluded_by_species(A.id_to_species(current)) then
			local idx1 = table.remove(this_db.recentPets, 1)
			table.insert(this_db.recentPets, idx1)
		end
		A.set_sum_msg_to_previouspet(this_db.recentPets[1])
		A.summon_pet(this_db.recentPets[1], true)
	else
		A.msg_no_previous_pet()
	end
end

--[[---------------------------------------------------------------------------
	Summon targeted pet
---------------------------------------------------------------------------]]--

function A.summon_targetpet()
	if stop_manual_summon() then return end
	if not UnitIsBattlePet 'target' then
		A.msg_target_is_not_battlepet()
		return
	end

	local target_species_id = UnitBattlePetSpeciesID 'target'
	local target_pet_name = C_PetJournal_GetPetInfoBySpeciesID(target_species_id) or ''
	local _, tarpet = C_PetJournal_FindPetIDByName(target_pet_name)
	local target_pet_link = tarpet and C_PetJournal_GetBattlePetLink(tarpet) or '[link: UNKNOWN]'

	if not C_PetJournal_GetOwnedBattlePetString(target_species_id) then
		if not UnitIsBattlePetCompanion 'target' then
			A.msg_target_is_not_companion_battlepet(target_pet_name)
		else
			A.msg_target_not_in_collection(target_pet_link, target_pet_name)
		end
		return
	end

	local current_pet = C_PetJournal_GetSummonedPetGUID()

	if not current_pet or C_PetJournal_GetPetInfoByPetID(current_pet) ~= target_species_id then
		A.summon_pet(tarpet, true)
		A.msg_target_summoned(target_pet_link)
	else
		A.msg_target_is_same(target_pet_link) -- Without web link
		-- A.msg_target_is_same(target_pet_link, target_pet_name) -- With web link
	end
end

--[[----------------------------------------------------------------------------
	Transition check
	One time action, after big transitions, like login, portals, entering instance, etc.
	Basically a standalone restore_pet func; in addition, it not only checks for presence
	of a pet, but also against the saved pet. This makes sure that a newly logged toon gets
	the same pet as the previous toon had at logout. We need more checks here than in
	restore_pet, as restore_pet is prefiltered by autoaction, and here we are not.
----------------------------------------------------------------------------]]--

-- Called by:
-- PLAYER_ENTERING_WORLD
-- PLAYER_MAP_CHANGED
-- PET_BATTLE_OVER
-- A.autoaction (true)
-- PetWalkerCharFavsCheckbox OnClick script
-- A.instance_toggle
-- A.auto_toggle

local first_transition = true
function A.transitioncheck(checks_done)
	-- What we mean with `checks_done` are the chacks from `stop_auto_summon`.
	if not checks_done then
		if A.is_initial_login then
			A.saved_pet_summonability_check()
			A.is_initial_login = nil
		end
		if nopet_instance() then
			A.events:unregister_summon_events()
			A.dismiss_pet()
			A.in_nopet_instance = true
			A.msg_nopet_instance_entered()
			return
		else
			-- User may change the setting while autoEnabled is off
			if db.autoEnabled then
				-- This must be the *only* place where register_summon_events is called!
				A.events:register_summon_events()
			end
			if A.in_nopet_instance then
				A.msg_nopet_instance_left()
			end
			A.in_nopet_instance = nil
		end
	end
	-- Can be called from e.g. the login/instance events, or `autoaction`.
	-- In the latter case, the checks are already done.
	-- Never run the stop_auto_summon check twice, as the 2nd one will always find a throttle.
	-- `checks_done` is true currently only when called by `autoaction`.

	-- TOOD:
	-- Don't do `stop_auto_summon` here.
	-- Don't do `new_pet` here.
	-- Just do verifications and `savepet`, and pass to `autoaction`.

	local now = time()
	if not checks_done and stop_auto_summon(now, true) then
		debugprint(
			'‹transitioncheck()› stopped by ‹stop_auto_summon()›; ‹pet_verified›:',
			A.pet_verified
		)
		return
	end

	--[[ If toon starts moving immediately after transition, then `restore_pet`
	might come before us. Also prevents redundant run in case we use both events
	NEW_AREA and ENTERING_WORLD. ]]
	if now - time_restore_pet < 6 then
		debugprint('‹transitioncheck()› aborted; less than 6s since ‹restore_pet()›')
		return
	end
	-- TODO: leverage nopet_instance() to get the instance ID
	A.current_zone = C_Map_GetBestMapForUnit 'player'
	local savedpet
	local actpet = C_PetJournal_GetSummonedPetGUID()
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	if not actpet or actpet ~= this_db.recentPets[1] then savedpet = this_db.recentPets[1] end
	if A.current_zone == 1970 then -- Pocopoc issue
		if A.id_to_species(savedpet) == 3247 or A.id_to_species(actpet) == 3247 then
			savedpet = this_db.recentPets[2]
		end
	end
	-- A previous All Pets session can leave an unrelated pet out on login.
	-- Only check on entry so explicit summons later in play still work.
	local pick_favorite = false
	if first_transition and rotating_char_favorites() then
		local last = savedpet or actpet
		if not last or not dbc.charFavs[last] or is_excluded_by_id(last) or not is_pet_summonable(last) then
			savedpet = nil
			pick_favorite = not dbc.charFavs[actpet]
		end
	end
	if pick_favorite then
		A.new_pet(now, false)
		-- Keep login pending if the journal is still empty or we hit the
		-- startup throttle. The existing movement handler will retry.
		if not A.pet_verified then return end
	elseif savedpet and savedpet_is_summonable then
		debugprint '‹transitioncheck()› restores saved pet'
		A.set_sum_msg_to_transcheck(savedpet)
		A.summon_pet(savedpet, false)
	--[[ Should only come into play if savedpet is still nil due to a slow
	loading process ]]
	elseif not actpet then
		debugprint '‹transitioncheck()› could not find saved pet; summoning new pet'
		A.msg_no_saved_pet()
		A.new_pet(now, false)
	end
	-- TODO: Do we still need this timestamp?
	time_restore_pet = now
	--[[ This is not 100% reliable here, but should do the trick most of the time. ]]
	first_transition = false
	A.pet_verified, savedpet_is_summonable = true, true
	-- Because we are unregistering now with every type of PLAYER_ENTERING_WORLD
	-- HACK: Called separately after entering world, bc of the possible early return
	-- A.events:register_summon_events()
	debugprint '‹transitioncheck()› completed'
end

--[[---------------------------------------------------------------------------
	Save pet
	Triggered by COMPANION_UPDATE
---------------------------------------------------------------------------]]--

function A.save_pet()
	-- Flag must be unset …
	-- when a pet is force-summoned by the Pet Journal when we put in a team slot,
	-- after entering world events.
	if not A.pet_verified then
		debugprint '‹save_pet()› ABORTED, pet not verified'
		return
	end
	local actpet = C_PetJournal_GetSummonedPetGUID()
	if not actpet or is_excluded_by_id(actpet) then
		debugprint '‹save_pet()› ABORTED, no ‹actpet› or ‹actpet› is excluded'
		return
	end
	-- NewRecents
	local this_db = dbc.charFavsEnabled and db.favsOnly and dbc or db
	if this_db.recentPets[1] == actpet then return end
	for i = #this_db.recentPets, 1, -1 do
		if this_db.recentPets[i] == actpet then
			table.remove(this_db.recentPets, i)
			debugprint('‹save_pet()› deduped recent pets at idx:', i)
			-- A.msg_recents_dupe_removed(i)
		end
	end
	table.insert(this_db.recentPets, 1, actpet)
	-- numRecents exists only in the global db! (issue 39)
	while #this_db.recentPets > db.numRecents do
		table.remove(this_db.recentPets)
	end
	-- TOOD:
	-- A.time_newpet_success = now
	-- debugprint 'Timer reset by save_pet()'
	A.debugprint_pet '‹save_pet()› completed'
end

--[[---------------------------------------------------------------------------
	Summon Pet
	Used in the Auto Summon function, and currently also in the
	Manual Summon function
---------------------------------------------------------------------------]]--

function A.summon_pet(pet, resettimer)
	if not pet then -- TODO: needed?
		debugprint '‹summon_pet()› called without ‹pet› arg!'
		return
	end
	if db.debugMode then
		local is_summonable, error_num, error_text = C_PetJournal_GetPetSummonInfo(pet)
		if not is_summonable then
			debugprint(
				'‹summon_pet()›: Something is wrong with our summonability check: pet cannot be summoned, ‹GetPetSummonInfo()› returned',
				is_summonable,
				error_num,
				error_text
			)
			return
		end
	end
	local now = time()
	A.pet_verified = true
	if resettimer then
		A.time_newpet_success = now
		-- TOOD:
		-- debugprint 'Timer reset by summon_pet()'
	end
	A.msg_pet_summon_success()
	C_PetJournal_SummonPetByGUID(pet)
end

--[[===========================================================================
	Pet pool
	Creating the POOL, from where the random pet is summoned.
	This can be, depending on user setting:
	— Global favorites
	— Per-character favorites
	— All available pets (except the exclusions). Note that this is affected by the
	filter settings in the Pet Journal, which means the player can create custom
	pools without changing his favorites.
===========================================================================]]--

-- The Collections UI can load after the first summon (or never load).
-- Use its filtered rows, but decide membership from the saved GUID set
-- independently of whether on_favsmode_set has installed the UI wrappers.
-- A missing item link during login is not evidence of pet deletion. Only
-- visible, owned entries can enter the pool, so stale GUIDs are harmless.
local function pool_entry(idx)
	local id, species, _, _, _, favorite = C_PetJournal_GetPetInfoByIndex(idx)
	if dbc.charFavsEnabled then favorite = dbc.charFavs[id] end
	return id, species, favorite
end

local function can_add_to_pool(species_id, pet_id)
	return not is_excluded_by_species(species_id) and is_pet_summonable(pet_id)
end

function A.initialize_pool(rerun)
	local pet_pool, pet_pool_favs, pet_pool_other = {}, {}, {}
	debugprint('‹initialize_pool()› called; rerun:', rerun)
	local now = time()
	local can_send_warning = now - time_pool_msg > 90 and db.newPetTimer ~= 0
	local idx = 1
	if db.favsOnly then
		-- "Favs Only"
		pet_pool_favs, pet_pool_other = nil, nil
		while true do
			local pet_id, species_id, favorite = pool_entry(idx)
			if not pet_id then break end
			if favorite and can_add_to_pool(species_id, pet_id) then
				table.insert(pet_pool, pet_id)
			end
			idx = idx + 1
		end
	elseif db.favsProbability == 1 then
		-- "All equal", treat favs as regulars
		pet_pool_favs, pet_pool_other = nil, nil
		while true do
			local pet_id, species_id = C_PetJournal_GetPetInfoByIndex(idx)
			if not pet_id then break end
			if can_add_to_pool(species_id, pet_id) then table.insert(pet_pool, pet_id) end
			idx = idx + 1
		end
	elseif db.favsProbability == 0 then
		-- "Regulars Only"
		pet_pool_favs, pet_pool_other = nil, nil
		while true do
			local pet_id, species_id, favorite = pool_entry(idx)
			if not pet_id then break end
			if not favorite and can_add_to_pool(species_id, pet_id) then
				table.insert(pet_pool, pet_id)
			end
			idx = idx + 1
		end
	else
		-- "Mixed", two pools
		while true do
			local pet_id, species_id, favorite = pool_entry(idx)
			if not pet_id then break end
			if can_add_to_pool(species_id, pet_id) then
				if favorite then
					table.insert(pet_pool_favs, pet_id)
				else
					table.insert(pet_pool_other, pet_id)
				end
			end
			idx = idx + 1
		end
		-- Foce-fix a low/zero pet pool.
		-- TODO: We should first try to clear any filters and search box text in th PJ, and
		-- only in a second step force-change PW's settings.
		if #pet_pool_favs < 1 or #pet_pool_other < 1 then
			db.favsProbability = 1
			A.msg_force_changed_pool()
			pet_pool = #pet_pool_other > 0 and pet_pool_other or pet_pool_favs
			pet_pool_favs, pet_pool_other = nil, nil
		else
			pet_pool = nil
		end
	end

	if pet_pool and #pet_pool < 1 then
		if db.favsOnly then
			-- An empty journal, restrictive search or alt without stars must
			-- never overwrite the account-wide selection or rotation timer.
			-- Drop any old All Pets cache and retry on the next request.
			A.pet_pool, A.pet_pool_favs, A.pet_pool_other = {}, nil, nil
			A.pool_initialized = false
			return
		end
		if rerun then
			if db.newPetTimer ~= 0 then
				db.newPetTimer = 0
				db.newPetTimer_reset_by_pw = true
			end
			if can_send_warning then
				A.msg_low_petpool(#pet_pool)
				time_pool_msg = now
			end
		else
			if db.favsProbability ~= 1 then
				db.favsProbability = 1
				db.favsProbability_reset_by_pw = true
			end
			A.msg_force_changed_pool()
			A.initialize_pool(true)
		end
		debugprint '‹initialize_pool()› failed!'
		return
	end

	A.pool_initialized = true
	A.pet_pool_favs, A.pet_pool_other, A.pet_pool =
		pet_pool_favs, pet_pool_other, pet_pool
	debugprint '‹initialize_pool()› completed'
end

--[[===========================================================================
	Char Favs
===========================================================================]]--

local function refresh_GUIpetlists(is_needed)
	if not is_needed and not (PetJournal and PetJournal:IsVisible()) then return end
	if A.petmatch_loaded then
		if PetMatch and PetMatch.EventBus then
			-- PetMatch uses its own custom event `PET_JOURNAL_UPDATED` for triggering updates.
			PetMatch.EventBus:Fire('PET_JOURNAL_UPDATED')
			debugprint '‹refresh_GUIpetlists()›: PetMatch updated'
		else
			-- Not a debugprint, as we rely on PetMatch users feedback.
			A.msg_petmatchAPI_changed()
		end
	else
		-- Should not be needed if PetMatch is loaded.
		-- Despite the widget functions cleanup in 12.1.7, this is still functional;
		-- but expect it to get removed soon.
		-- https://www.townlong-yak.com/framexml/live/Blizzard_Collections/Shared/Blizzard_PetCollection.lua#243
		PetJournal_UpdatePetList()
		debugprint '‹refresh_GUIpetlists()›: PetJournal updated'
	end
end

local C_PetJournal_PetIsFavorite_orig, C_PetJournal_SetFavorite_orig, C_PetJournal_GetPetInfoByIndex_orig

-- Largely unaltered code from NugMiniPet
-- An extremely ugly hack, but probably the only way to make char favs recognized as favs
-- universally, i.e. also outside PW (Pet Hournal, PetMatch).
-- The fav markers never worked in Rematch and I haven't investigated why; probably it uses
-- `GetPetInfoByPetID` which we don't modify. (The Set Favorite in Rematch's context menu
-- used to work – until 12.1 or 12.1.7, not sure.)
function A.on_favsmode_set()
	debugprint '‹on_favsmode_set()› called'

	if dbc.charFavsEnabled then
		C_PetJournal_PetIsFavorite_orig = C_PetJournal_PetIsFavorite_orig or C_PetJournal_PetIsFavorite
		C_PetJournal_SetFavorite_orig = C_PetJournal_SetFavorite_orig or C_PetJournal_SetFavorite
		C_PetJournal_GetPetInfoByIndex_orig = C_PetJournal_GetPetInfoByIndex_orig or C_PetJournal_GetPetInfoByIndex

		C_PetJournal_PetIsFavorite = function(petID) return dbc.charFavs[petID] or false end

		C_PetJournal_SetFavorite = function(petID, new)
			if new == 1 then
				dbc.charFavs[petID] = true
			else
				dbc.charFavs[petID] = nil
			end
			-- Immediately update pet lists, and run whatever we run @ PET_JOURNAL_LIST_UPDATE
			refresh_GUIpetlists(true)
			A.PET_JOURNAL_LIST_UPDATE()
		end
		-- https://warcraft.wiki.gg/wiki/API:C_PetJournal.GetPetInfoByIndex
		C_PetJournal_GetPetInfoByIndex = function(...)
			local petID, speciesID, owned, customName, level, favorite, isRevoked, speciesName, icon, petType, companionID, tooltip, description, isWild, canBattle, isTradeable, isUnique, obtainable, future1, future2 = C_PetJournal_GetPetInfoByIndex_orig(...)
			local char_favorite = C_PetJournal_PetIsFavorite(petID)
			return petID, speciesID, owned, customName, level, char_favorite, isRevoked, speciesName, icon, petType, companionID, tooltip, description, isWild, canBattle, isTradeable, isUnique, obtainable, future1, future2
		end
	else
		if C_PetJournal_PetIsFavorite_orig then C_PetJournal_PetIsFavorite = C_PetJournal_PetIsFavorite_orig end
		if C_PetJournal_SetFavorite_orig then C_PetJournal_SetFavorite = C_PetJournal_SetFavorite_orig end
		if C_PetJournal_GetPetInfoByIndex_orig then C_PetJournal_GetPetInfoByIndex = C_PetJournal_GetPetInfoByIndex_orig end
	end

	_G.C_PetJournal.PetIsFavorite = C_PetJournal_PetIsFavorite
	_G.C_PetJournal.SetFavorite = C_PetJournal_SetFavorite
	_G.C_PetJournal.GetPetInfoByIndex = C_PetJournal_GetPetInfoByIndex

	-- We have to do this here too because toggling cfavs triggers the function.
	refresh_GUIpetlists()
	A.PET_JOURNAL_LIST_UPDATE()

	debugprint '‹on_favsmode_set()› completed'
end

--[[===========================================================================
	GUI stuff for Pet Journal
===========================================================================]]--

--[[
We disabled most of the GUI elements, since now we have more settings than we
can fit there. We leave the CharFavorites checkbox, because it makes sense to
see at a glance (in the opened Pet Journal) what type of favs are enabled.
]]

function A.create_cfavs_checkbox()
	local btn =
		CreateFrame('CheckButton', 'PetWalkerCharFavsCheckbox', PetJournal, 'UICheckButtonTemplate')
	btn:SetSize(26, 26)
	btn:SetHitRectInsets(-2, -80, -2, -2)
	if A.petmatch_loaded then
		-- Positioning for the PetMatch GUI
		btn:SetPoint('BOTTOMLEFT', PetJournal, 'BOTTOMLEFT', 330, 1)
	else
		-- Blizz Pet Journal; takes the Rematch checkbox into account
		btn:SetPoint('BOTTOMLEFT', PetJournal, 'BOTTOMLEFT', 400, 1)
	end
	-- btn:SetChecked(dbc.charFavsEnabled)
	btn:SetScript('OnEnter', function(self)
		GameTooltip:SetOwner(self, 'ANCHOR_TOPLEFT')
		GameTooltip:AddLine('\124cnDIM_GREEN_FONT_COLOR:PetWalker')
		GameTooltip:AddLine(
			'Select this to use per-character favorites, or toggle with \124cnORANGE_FONT_COLOR:/pw c\124r.'
		)
		GameTooltip:AddLine(
			'Toggle favs/all: \124cnORANGE_FONT_COLOR:/pw f\124r | Status: \124cnORANGE_FONT_COLOR:/pw s\124r | Help & all commands: \124cnORANGE_FONT_COLOR:/pw h\124r'
		)
		GameTooltip:Show()
	end)
	btn:SetScript('OnClick', function()
		dbc.charFavsEnabled = not dbc.charFavsEnabled
		btn:SetChecked(dbc.charFavsEnabled)
		A.on_favsmode_set()
		if db.autoEnabled then A.transitioncheck() end
	end)
	btn:SetScript('OnLeave', function() GameTooltip:Hide() end)
	local label = btn:CreateFontString(nil, 'OVERLAY')
	label:SetFontObject(GameFontNormal)
	label:SetPoint('LEFT', btn, 'RIGHT', 0, 0)
	label:SetText 'Char Favs (PW)'
	return btn, label
end
