#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <dhooks>
#include <tf2_stocks>
#include <tf2attributes>

#pragma semicolon 1

public Plugin myinfo = {
	name = "[TF2] Genuine syringes",
	author = "bigmazi",
	description = "Players see actual syringes received from server instead of client-side effects",
	version = "1.0.0.0",
	url = "https://steamcommunity.com/id/bmazi"
}


// Useful macros
// -----------------------------------------------------------------------------

#define CHAT PrintToChatAll
#define CHATVECTOR(%1) PrintToChatAll("%s: %f %f %f", #%1, %1[0], %1[1], %1[2])
#define FOR_MaxClients(%1) for (int %1 = 1; %1 < MaxClients; ++%1)
#define FOR_ARRAY(%1,%2) for (int %1 = 0; %1 < sizeof(%2); ++%1)
#define VZERO view_as<float>({0.0,0.0,0.0})
#define RND_ITEM(%1) %1[GetRandomInt(0, sizeof(%1) - 1)]
#define CELLS_TO_BYTES(%1) ((%1) << 2)



// Game data types
// -----------------------------------------------------------------------------

enum struct cplane_t
{
	float normal[3];
	float dist;
	char type_signbits_pad_pad[4];
}

enum struct csurface_t
{
	Address name;
	int surfaceProps2bytes_flags2bytes;
}

enum struct CBaseTrace
{
	float startpos[3];
	float endpos[3];
	cplane_t plane;
	
	float fraction;
	
	int contents;
	char dispFlags2bytes_allsolid_startsolid[4];
}

enum struct trace_t
{
	CBaseTrace base;
	
	float fractionleftsolid;
	csurface_t surface;

	int hitgroup;
	char physicsbone[2];
	
	Address m_pEnt;

	int hitbox;
}



// Custom data types
// -----------------------------------------------------------------------------

enum struct ModifiedWeapon
{
	float originalProjectileTypeAttributeValue;
	int hookIdPre;
	int hookIdPost;
}

enum struct StuckProjectile
{
	int reference;
	float removalTime;
}

enum struct CallingContext
{
	bool awaitingSyringeCreation;
	bool awaitingSyringeDestruction;
	int createdSyringe;
	int syringeThatWasTouched;
	int touchedEntity;
}

enum struct Assets
{
	int mdlidx_defaultProjectile;
	int effect_impact;
	int effect_fakeSyringe;
	int vfx_trails[2];
	int vfx_critTrails[2];
	int decal_fleshHit[5];
}



// Compile-time constants
// -----------------------------------------------------------------------------

#define REPURPOSED_WEAPON_STORAGE_SIGNATURE_CELLS 4

#define PATTACH_ABSORIGIN 0
#define PATTACH_ABSORIGIN_FOLLOW 1
#define PATTACH_ROOTBONE_FOLLOW 6
#define PATTACH_POINT_FOLLOW 4

#define OUT_OF_BOUNDS {-1000.0,-1000.0,-1000.0}

#define EF_NOSHADOW 0x010
#define EF_NODRAW 0x020

#define WORLDSPAWN 0

#define ENTS_ARRAY_SIZE 2049

#define DEFIDX_SYRINGEGUN 17
#define DEFIDX_BLUTSAUGER 36
#define DEFIDX_OVERDOSE  412

#define override_projectile_type 280

#define FLOAT_TF_PROJECTILE_NONE    0.0
#define FLOAT_TF_PROJECTILE_ROCKET  2.0
#define FLOAT_TF_PROJECTILE_SYRINGE 5.0

#define DEFAULT_PROJECTILE_MODEL "models/weapons/w_models/w_syringe_proj.mdl"

#define HAD_NO_ATTRIBUTE -1337.0

#define STUCK_PROJECTILES_RING_SIZE 64
#define STUCK_PROJECTILES_RING_MASK (STUCK_PROJECTILES_RING_SIZE - 1)

#define STUCK_PROJECTILE_LIFETIME       5
#define STUCK_PROJECTILE_LIFETIME_FLOAT 5.0



// Constants that are initialized on plugin startup
// -----------------------------------------------------------------------------

DHookSetup gSetup__CTFWeaponBase_PrimaryAttack;

Address gAddress__g_TouchTrace;

int gOffset__CTFBaseProjectile__m_bCritical;
int gOffset__CBaseEntity__m_fEffects;
int gOffset__CBaseEntity__m_iTeamNum;
int gOffset__CBaseEntity__m_nModelIndex;
int gOffset__CBaseAnimating__m_nSkin;
int gOffset__CTFWeaponBase__m_szTracerName;

ConVar sm_genuine_syringes_plugin_enabled;



// Dynamic global data
// -----------------------------------------------------------------------------

Assets g_assets;

int g_references[ENTS_ARRAY_SIZE];

StuckProjectile g_stuckProjectiles[STUCK_PROJECTILES_RING_SIZE];
int g_stuckProjectilesCreatedCount;
int g_stuckProjectilesRemovedCount;

CallingContext g_ctx;

char g_stringBuffer[PLATFORM_MAX_PATH];



// Utility functions
// -----------------------------------------------------------------------------

stock DHookSetup SetupVtableHook(GameData conf, const char[] functionName)
{	
	DHookSetup setup = DHookCreateFromConf(conf, functionName);
	
	if (!setup)
		SetFailState("Couldn't setup hook for \"%s\"!", functionName);
	
	return setup;
}

stock int PrecacheEffectDispatch(const char[] name)
{
	static int table = INVALID_STRING_TABLE;
	
	if (table == INVALID_STRING_TABLE)
	{
		table = FindStringTable("EffectDispatch");
	}
	
	int result = INVALID_STRING_INDEX;
	
	if (table != INVALID_STRING_TABLE)
	{
		result = FindStringIndex(table, name);
		
		if (result == INVALID_STRING_INDEX)
		{
			AddToStringTable(table, name);		
			result = FindStringIndex(table, name);
		}
	}
	
	return result;
}

stock int PrecacheParticleSystem(const char[] name)
{	
	static int table = INVALID_STRING_TABLE;
	
	if (table == INVALID_STRING_TABLE)
	{
		table = FindStringTable("ParticleEffectNames");
	}
	
	int result = INVALID_STRING_INDEX;
	
	if (table != INVALID_STRING_TABLE)
	{
		result = FindStringIndex(table, name);
		
		if (result == INVALID_STRING_INDEX)
		{
			AddToStringTable(table, name);		
			result = FindStringIndex(table, name);
		}
	}
	
	return result;
}

stock void SendTempVfx(
	int vfx, int entity, int attachType,
	const float pos[3] = OUT_OF_BOUNDS, const float ang[3] = NULL_VECTOR)
{
	TE_Start("TFParticleEffect");
	TE_WriteFloat("m_vecOrigin[0]", pos[0]);
	TE_WriteFloat("m_vecOrigin[1]", pos[1]);
	TE_WriteFloat("m_vecOrigin[2]", pos[2]);
	TE_WriteFloat("m_vecStart[0]", 0.0);
	TE_WriteFloat("m_vecStart[1]", 0.0);
	TE_WriteFloat("m_vecStart[2]", 0.0);
	TE_WriteVector("m_vecAngles", ang);
	TE_WriteNum("m_iParticleSystemIndex", vfx);
	TE_WriteNum("entindex", entity);
	TE_WriteNum("m_iAttachType", attachType);
	TE_WriteNum("m_bResetParticles", 1);
	TE_SendToAll();
}

stock int Load32(Address address)
{
	return LoadFromAddress(address, NumberType_Int32);
}

stock int Load32Offset(Address address, int offset)
{
	return LoadFromAddress(address + view_as<Address>(offset), NumberType_Int32);
}

stock void Store32Offset(Address address, int offset, int value)
{
	StoreToAddress(address + view_as<Address>(offset), value, NumberType_Int32);
}

stock void LoadVector(Address baseAddress, int vectorOffset, float result[3])
{	
	Address pVector = baseAddress + view_as<Address>(vectorOffset);
	
	FOR_ARRAY(i, result)
	{
		result[i] = view_as<float>(Load32Offset(pVector, CELLS_TO_BYTES(i)));
	}
}

stock void Store32(Address address, int value)
{
	StoreToAddress(address, value, NumberType_Int32);
}

stock int ReadRepurposedWeaponData(int weapon, int slot)
{
	int offset =
		  gOffset__CTFWeaponBase__m_szTracerName
		+ CELLS_TO_BYTES(1 + REPURPOSED_WEAPON_STORAGE_SIGNATURE_CELLS + slot);
	
	return GetEntData(weapon, offset);
}

stock void WriteRepurposedWeaponData(int weapon, int slot, int value)
{
	int offset =
		  gOffset__CTFWeaponBase__m_szTracerName
		+ CELLS_TO_BYTES(1 + REPURPOSED_WEAPON_STORAGE_SIGNATURE_CELLS + slot);
	
	SetEntData(weapon, offset, value);
}

stock float ReadRepurposedWeaponDataF(int weapon, int slot)
{
	return view_as<float>(ReadRepurposedWeaponData(weapon, slot));
}

stock void WriteRepurposedWeaponDataF(int weapon, int slot, float value)
{
	WriteRepurposedWeaponData(weapon, slot, view_as<int>(value));
}

stock void ReadRepurposedWeaponStorageSignature(int weapon, char signature[17])
{
	int out = 0;
	
	for (int i = 0; i < REPURPOSED_WEAPON_STORAGE_SIGNATURE_CELLS; i++)
	{
		int slot = i - REPURPOSED_WEAPON_STORAGE_SIGNATURE_CELLS;
		int cell = ReadRepurposedWeaponData(weapon, slot);
		
		signature[out++] = view_as<char>((cell & 0x000000FF) >> 0x00);
		signature[out++] = view_as<char>((cell & 0x0000FF00) >> 0x08);
		signature[out++] = view_as<char>((cell & 0x00FF0000) >> 0x10);
		signature[out++] = view_as<char>((cell & 0xFF000000) >> 0x18);
	}
	
	signature[out] = '\0';
}

stock int GetProp(int entity, const char[] prop)
{
	return GetEntProp(entity, Prop_Send, prop);
}

stock void SetProp(int entity, const char[] prop, int value)
{
	return GetEntProp(entity, Prop_Send, prop);
}

stock int GetPrimaryWeapon(int player)
{
	return GetPlayerWeaponSlot(player, 0);
}

stock int GetSecondaryWeapon(int player)
{
	return GetPlayerWeaponSlot(player, 1);
}

stock int GetTeamSkin(int entity)
{
	return -2 + GetEntData(entity, gOffset__CBaseEntity__m_iTeamNum);
}

stock void DispatchImpact(Address pTrace, int entity)
{	
	float start[3];
	LoadVector(pTrace, CELLS_TO_BYTES(CBaseTrace::startpos), start);
	
	float end[3];
	LoadVector(pTrace, CELLS_TO_BYTES(CBaseTrace::endpos), end);
	
	int surfaceProps = 0xFFFF & Load32Offset(
		pTrace, CELLS_TO_BYTES(trace_t::surface + csurface_t::surfaceProps2bytes_flags2bytes)
	);
	
	int damageType =
		DMG_BULLET | DMG_USEDISTANCEMOD | DMG_NOCLOSEDISTANCEMOD | DMG_PREVENT_PHYSICS_FORCE;
	
	int hitbox = Load32Offset(pTrace, CELLS_TO_BYTES(trace_t::hitbox));
	
	TE_Start("EffectDispatch");
	TE_WriteFloat("m_vOrigin[0]", end[0]);
	TE_WriteFloat("m_vOrigin[1]", end[1]);
	TE_WriteFloat("m_vOrigin[2]", end[2]);
	TE_WriteFloat("m_vStart[0]", start[0]);
	TE_WriteFloat("m_vStart[1]", start[1]);
	TE_WriteFloat("m_vStart[2]", start[2]);
	TE_WriteNum("m_nSurfaceProp", surfaceProps);
	TE_WriteNum("m_iEffectName", g_assets.effect_impact);
	TE_WriteNum("m_nDamageType", damageType);
	TE_WriteNum("m_nHitBox", hitbox);
	TE_WriteNum("entindex", entity);
	TE_SendToAll();
}

stock void DispatchFleshHitDecal(Address pTrace, int victim)
{	
	float start[3];
	LoadVector(pTrace, CELLS_TO_BYTES(CBaseTrace::startpos), start);
	
	float end[3];
	LoadVector(pTrace, CELLS_TO_BYTES(CBaseTrace::endpos), end);
	
	int hitbox = Load32Offset(pTrace, trace_t::hitbox);
	
	TE_Start("Entity Decal");	
	TE_WriteVector("m_vecOrigin", end);
	TE_WriteVector("m_vecStart", start);
	TE_WriteNum("m_nEntity", victim);
	TE_WriteNum("m_nHitbox", hitbox);
	TE_WriteNum("m_nIndex", RND_ITEM(g_assets.decal_fleshHit));	
	TE_SendToAll();
}

stock void DebugPos(const float pos[3])
{
	int vfx = PrecacheParticleSystem("sapper_coreflash");
	SendTempVfx(vfx, -1, PATTACH_ABSORIGIN, pos);
}



// Domain-specific procedures
// -----------------------------------------------------------------------------

void CacheOffsets()
{
	gOffset__CTFBaseProjectile__m_bCritical =
		-4 + FindSendPropInfo("CTFBaseProjectile", "m_vInitialVelocity");
	
	gOffset__CBaseEntity__m_fEffects =
		FindSendPropInfo("CBaseEntity", "m_fEffects");
	
	gOffset__CBaseEntity__m_iTeamNum =
		FindSendPropInfo("CBaseEntity", "m_iTeamNum");
	
	gOffset__CBaseEntity__m_nModelIndex =
		FindSendPropInfo("CBaseEntity", "m_nModelIndex");
	
	gOffset__CBaseAnimating__m_nSkin =
		FindSendPropInfo("CBaseAnimating", "m_nSkin");
	
	gOffset__CTFWeaponBase__m_szTracerName =
		-128 + FindSendPropInfo("CTFWeaponBase", "m_bResetParity");
}

void SignRepurposedWeaponStorage(int weapon)
{
	WriteRepurposedWeaponData(weapon, -4, 0x756E6567); // genu
	WriteRepurposedWeaponData(weapon, -3, 0x2D656E69); // ine-
	WriteRepurposedWeaponData(weapon, -2, 0x69727973); // syri
	WriteRepurposedWeaponData(weapon, -1, 0x7365676E); // nges
}

bool HookWeapon(int weapon)
{	
	int pre = DHookEntity(
		gSetup__CTFWeaponBase_PrimaryAttack,
		false,
		weapon,
		_,
		OnPrimaryAttack
	);
	
	int post = DHookEntity(
		gSetup__CTFWeaponBase_PrimaryAttack,
		true,
		weapon,
		_,
		OnPrimaryAttackPost
	);
	
	WriteRepurposedWeaponData(weapon, ModifiedWeapon::hookIdPre, pre);
	WriteRepurposedWeaponData(weapon, ModifiedWeapon::hookIdPost, post);
	
	return !!pre && !!post;
}

bool GetProjectileTypeAttributeValue(int entity, float& result)
{
	Address pAttribute = TF2Attrib_GetByDefIndex(entity, override_projectile_type);
	
	if (pAttribute)
	{
		result = TF2Attrib_GetValue(pAttribute);
		return true;
	}
	else
	{
		result = 0.0;
		return false;
	}
}

void SetProjectileTypeAttributeValue(int entity, float value)
{
	TF2Attrib_SetByDefIndex(entity, override_projectile_type, value);
}

void EnablePluginEffectForWeapon(int weapon, bool wasAttrOverridden, float originalAttr)
{
	SignRepurposedWeaponStorage(weapon);
	
	if (!HookWeapon(weapon))
		return;
	
	SetProjectileTypeAttributeValue(weapon, FLOAT_TF_PROJECTILE_ROCKET);
	
	g_references[weapon] = EntIndexToEntRef(weapon);
	
	WriteRepurposedWeaponDataF(
		weapon,
		ModifiedWeapon::originalProjectileTypeAttributeValue,
		wasAttrOverridden ? originalAttr : HAD_NO_ATTRIBUTE
	);
}

void TryDisablePluginEffectForWeapon(int weapon)
{
	if (weapon == -1)
		return;
	
	if (EntIndexToEntRef(weapon) != g_references[weapon])
		return;
	
	float originalAttr = ReadRepurposedWeaponDataF(
		weapon,
		ModifiedWeapon::originalProjectileTypeAttributeValue
	);
	
	if (originalAttr == HAD_NO_ATTRIBUTE)
	{
		TF2Attrib_RemoveByDefIndex(weapon, override_projectile_type);
	}
	else
	{
		SetProjectileTypeAttributeValue(weapon, originalAttr);
	}
	
	int hookIdPre = ReadRepurposedWeaponData(
		weapon,
		ModifiedWeapon::hookIdPre
	);
	
	int hookIdPost = ReadRepurposedWeaponData(
		weapon,
		ModifiedWeapon::hookIdPost
	);
	
	DHookRemoveHookID(hookIdPre);
	DHookRemoveHookID(hookIdPost);
	
	g_references[weapon] = -1;
}

void EnablePluginEffectForPlayer(int player)
{
	int primary = GetPrimaryWeapon(player);
	
	if (primary != -1)
	{
		// 0         10        20
		// 012345678901234567890123456789
		//            ^ idx = 11      ^ size >= 27      
		// tf_weapon_syringegun_medic0
		
		char cls[32];
		GetEntityClassname(primary, cls, sizeof(cls));
		
		if (cls[11] == 'y' && StrEqual(cls, "tf_weapon_syringegun_medic"))
		{
			float overrideValue;
			bool isOverridden = GetProjectileTypeAttributeValue(primary, overrideValue);
			
			bool shouldAffect =
				   !isOverridden
				|| overrideValue == FLOAT_TF_PROJECTILE_SYRINGE
				|| overrideValue == FLOAT_TF_PROJECTILE_NONE;
			
			if (shouldAffect)
			{
				EnablePluginEffectForWeapon(primary, isOverridden, overrideValue);
			}
			
		}
		else
		{
			float overrideValue;
			bool isOverridden = GetProjectileTypeAttributeValue(primary, overrideValue);
			
			if (overrideValue == FLOAT_TF_PROJECTILE_SYRINGE)
			{
				EnablePluginEffectForWeapon(primary, isOverridden, overrideValue);
			}
		}
	}
	
	int secondary = GetSecondaryWeapon(player);
	
	if (secondary != -1)
	{
		float overrideValue;
		bool isOverridden = GetProjectileTypeAttributeValue(secondary, overrideValue);
		
		if (overrideValue == FLOAT_TF_PROJECTILE_SYRINGE)
		{
			EnablePluginEffectForWeapon(secondary, isOverridden, overrideValue);
		}
	}
}

void DisablePluginEffectForPlayer(int player)
{
	TryDisablePluginEffectForWeapon(GetPrimaryWeapon(player));
	TryDisablePluginEffectForWeapon(GetSecondaryWeapon(player));
}

void EnablePluginEffect()
{
	AddTempEntHook("EffectDispatch", OnEffectDispatch);
	HookEvent("post_inventory_application", post_inventory_application);
	
	FOR_MaxClients(player)
	{
		if (IsClientInGame(player))
		{
			EnablePluginEffectForPlayer(player);
		}
	}
}

void DisablePluginEffect()
{
	RemoveTempEntHook("EffectDispatch", OnEffectDispatch);
	UnhookEvent("post_inventory_application", post_inventory_application);
	
	FOR_MaxClients(player)
	{
		if (IsClientInGame(player))
		{
			DisablePluginEffectForPlayer(player);
		}
	}
}

void StickProp(int syringe, const float pos[3], const float dir[3], const float ang[3])
{	
	int mdl = GetEntData(syringe, gOffset__CBaseEntity__m_nModelIndex, 2);
	int skin = GetEntData(syringe, gOffset__CBaseAnimating__m_nSkin);
	
	if (skin == 0)
	{
		float vel[3];
		vel = dir;
		ScaleVector(vel, 0.1);	
		
		TE_Start("Client Projectile");
		TE_WriteVector("m_vecOrigin", pos);
		TE_WriteVector("m_vecVelocity", vel);
		TE_WriteNum("m_nModelIndex", mdl);
		TE_WriteNum("m_nLifeTime", STUCK_PROJECTILE_LIFETIME);
		TE_WriteNum("m_hOwner", -1);
		TE_SendToAll();
	}
	else
	{
		int prop = CreateEntityByName("prop_dynamic");
		
		if (prop != -1)
		{
			SetEntData(prop, gOffset__CBaseEntity__m_fEffects, EF_NOSHADOW, _, true);
			SetEntData(prop, gOffset__CBaseAnimating__m_nSkin, skin, _, true);
			
			if (mdl == g_assets.mdlidx_defaultProjectile)
			{
				SetEntityModel(prop, DEFAULT_PROJECTILE_MODEL);	
			}
			else
			{
				GetEntPropString(
					syringe, Prop_Data, "m_ModelName",
					g_stringBuffer, sizeof(g_stringBuffer)
				);
				
				SetEntityModel(prop, g_stringBuffer);	
			}
			
			TeleportEntity(prop, pos, ang, NULL_VECTOR);
			
			int cursor = g_stuckProjectilesCreatedCount & STUCK_PROJECTILES_RING_MASK;
			g_stuckProjectilesCreatedCount += 1;
			
			if (TryRemoveStuckProjectileAt(cursor))
			{
				g_stuckProjectilesRemovedCount += 1;
			}
			
			g_stuckProjectiles[cursor].reference = EntIndexToEntRef(prop);
			
			g_stuckProjectiles[cursor].removalTime =
				GetGameTime() + STUCK_PROJECTILE_LIFETIME_FLOAT;
		}
	}
}

bool TryRemoveStuckProjectileAt(int cursor)
{
	int entIndex = EntRefToEntIndex(g_stuckProjectiles[cursor].reference);
	
	if (entIndex > WORLDSPAWN)
	{
		RemoveEntity(g_stuckProjectiles[cursor].reference);
		return true;
	}
	else
	{
		return false;
	}
}



// Hooks
// -----------------------------------------------------------------------------

void OnPluginToggled(ConVar cvar, const char[] oldval, const char[] newval)
{
	bool oldBoolVal = !!StringToInt(oldval);
	bool newBoolVal = !!StringToInt(newval);
	
	if (newBoolVal != oldBoolVal)
	{
		if (newBoolVal)
		{
			EnablePluginEffect();
		}
		else
		{
			DisablePluginEffect();
		}
	}
}

void post_inventory_application(Event event, const char[] name, bool dontBroadcast)
{
	int userid = event.GetInt("userid");	
	int player = GetClientOfUserId(userid);
	
	if (player != -1)
	{
		EnablePluginEffectForPlayer(player);
	}
}

Action OnSyringeTouch(int syringe, int other)
{
	g_ctx.awaitingSyringeDestruction = true;
	g_ctx.syringeThatWasTouched = syringe;
	g_ctx.touchedEntity = other;
}

void OnSyringeTouchPost(int syringe, int other)
{
	g_ctx.awaitingSyringeDestruction = false;
	g_ctx.syringeThatWasTouched = -1;
	g_ctx.touchedEntity = -1;
}

Action OnEffectDispatch(const char[] te_name, const int[] clients, int numClients, float delay)
{	
	return TE_ReadNum("m_iEffectName") == g_assets.effect_fakeSyringe
		? Plugin_Handled
		: Plugin_Continue;
}


MRESReturn OnPrimaryAttack(int weapon)
{
	g_ctx.awaitingSyringeCreation = true;
	g_ctx.createdSyringe = -1;
	
	SetProjectileTypeAttributeValue(weapon, FLOAT_TF_PROJECTILE_SYRINGE);
	
	return MRES_Ignored;
}

MRESReturn OnPrimaryAttackPost(int weapon)
{
	g_ctx.awaitingSyringeCreation = false;
	
	int syringe = g_ctx.createdSyringe;
	g_ctx.createdSyringe = -1;
	
	SetProjectileTypeAttributeValue(weapon, FLOAT_TF_PROJECTILE_ROCKET);
	
	if (IsValidEntity(syringe))
	{
		int effects = GetEntData(syringe, gOffset__CBaseEntity__m_fEffects);	
		effects |= EF_NOSHADOW;
		effects &= ~EF_NODRAW;
		SetEntData(syringe, gOffset__CBaseEntity__m_fEffects, effects, _, true);
		
		int flags = GetEdictFlags(syringe);
		flags &= ~FL_EDICT_DONTSEND;	
		SetEdictFlags(syringe, flags);
		
		int skin = GetTeamSkin(syringe);
		SetEntData(syringe, gOffset__CBaseAnimating__m_nSkin, skin, _, true);
		
		bool crit = !!GetEntData(syringe, gOffset__CTFBaseProjectile__m_bCritical, 1);
		
		SendTempVfx(
			(crit ? g_assets.vfx_critTrails : g_assets.vfx_trails)[skin],
			syringe,
			PATTACH_ABSORIGIN_FOLLOW
		);
	}
	
	return MRES_Ignored;
}



// Forwards
// -----------------------------------------------------------------------------

public void OnGameFrame()
{
	if (g_stuckProjectilesRemovedCount == g_stuckProjectilesCreatedCount)
		return;
	
	float now = GetGameTime();
	
	for (
		int propSerialNum = g_stuckProjectilesRemovedCount;
		propSerialNum < g_stuckProjectilesCreatedCount;
		propSerialNum++)
	{
		int cursor = propSerialNum & STUCK_PROJECTILES_RING_MASK;
		
		if (now > g_stuckProjectiles[cursor].removalTime)
		{
			TryRemoveStuckProjectileAt(cursor);			
			g_stuckProjectilesRemovedCount += 1;
		}
		else
		{
			break;
		}
	}
}

public void OnEntityCreated(int entity, const char[] cls)
{
	// 0         10
	// 01234567890123456789
	//                ^ idx = 15
	// tf_projectile_syringe
	
	if (!g_ctx.awaitingSyringeCreation)
		return;
	
	if (cls[15] != 'y')
		return;
	
	if (!StrEqual(cls, "tf_projectile_syringe"))
		return;
	
	g_ctx.awaitingSyringeCreation = false;
	g_ctx.createdSyringe = entity;
	
	SDKHook(entity, SDKHook_Touch, OnSyringeTouch);
	SDKHook(entity, SDKHook_TouchPost, OnSyringeTouchPost);
}

public void OnEntityDestroyed(int entity)
{
	if (!g_ctx.awaitingSyringeDestruction)
		return;
	
	if (entity != g_ctx.syringeThatWasTouched)
		return;
	
	g_ctx.awaitingSyringeDestruction = false;
	
	float pos[3];
	GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", pos);
	
	float ang[3];
	GetEntPropVector(entity, Prop_Data, "m_angAbsRotation", ang);
	
	float dir[3];
	GetAngleVectors(ang, dir, NULL_VECTOR, NULL_VECTOR);
	
	int other = g_ctx.touchedEntity;
	
	if (other == WORLDSPAWN)
	{
		int surface = Load32Offset(
			gAddress__g_TouchTrace,
			CELLS_TO_BYTES(trace_t::surface + csurface_t::surfaceProps2bytes_flags2bytes)
		);
		
		int flags = surface >> 16;
		
		if (!(flags & (SURF_SKY | SURF_SKY2D | SURF_NODRAW)))
		{
			DispatchImpact(gAddress__g_TouchTrace, other);
			StickProp(entity, pos, dir, ang);
		}
	}
	else
	{
		if (1 <= other <= MaxClients)
		{
			int syringeTeam = GetEntData(entity, gOffset__CBaseEntity__m_iTeamNum);
			int otherTeam = GetEntData(other, gOffset__CBaseEntity__m_iTeamNum);
			
			if (syringeTeam != otherTeam)
			{
				DispatchFleshHitDecal(gAddress__g_TouchTrace, other);
			}
		}
		else
		{
			DispatchImpact(gAddress__g_TouchTrace, other);
		}
	}
}

public void OnMapStart()
{
	g_stuckProjectilesCreatedCount = 0;
	g_stuckProjectilesRemovedCount = 0;
	
	g_assets.mdlidx_defaultProjectile = PrecacheModel(DEFAULT_PROJECTILE_MODEL);
	
	g_assets.effect_impact = PrecacheEffectDispatch("Impact");
	g_assets.effect_fakeSyringe = PrecacheEffectDispatch("ClientProjectile_Syringe");
	
	g_assets.vfx_trails[0] = PrecacheParticleSystem("nailtrails_medic_red");
	g_assets.vfx_trails[1] = PrecacheParticleSystem("nailtrails_medic_blue");
	
	g_assets.vfx_critTrails[0] = PrecacheParticleSystem("nailtrails_medic_red_crit");
	g_assets.vfx_critTrails[1] = PrecacheParticleSystem("nailtrails_medic_blue_crit");
	
	{
		//            0         10
		//            01234567890123456789
		//                              ^ idx = 18
		char buf[] = "decals/flesh/blood?_subrect";
		
		FOR_ARRAY(i, g_assets.decal_fleshHit)
		{
			buf[18] = i + '1';
			g_assets.decal_fleshHit[i] = PrecacheDecal(buf);
		}
	}
}

public void OnPluginStart()
{
	CacheOffsets();
	
	GameData conf = new GameData("tf2.genuine-syringes");
	
	if (!conf)
		SetFailState("Couldn't load \"%s\" file!", "tf2.genuine-syringes");
	
	gSetup__CTFWeaponBase_PrimaryAttack =
		SetupVtableHook(conf, "CTFWeaponBase::PrimaryAttack");
	
	gAddress__g_TouchTrace = conf.GetAddress("g_TouchTrace");
	
	if (!gAddress__g_TouchTrace)
		SetFailState("Couldn't find address of \"g_TouchTrace\"");
	
	sm_genuine_syringes_plugin_enabled = CreateConVar(
		"sm_genuine_syringes_plugin_enabled",
		"1",
		"Players see actual syringes received from server instead of client-side effects",
		0,
		true, 0.0,
		true, 1.0
	);
	
	if (sm_genuine_syringes_plugin_enabled.BoolValue)
	{
		EnablePluginEffect();
	}
	
	HookConVarChange(
		sm_genuine_syringes_plugin_enabled,
		OnPluginToggled
	);
}

public void OnPluginEnd()
{
	FOR_ARRAY(cursor, g_stuckProjectiles)
	{
		TryRemoveStuckProjectileAt(cursor);
	}
	
	if (sm_genuine_syringes_plugin_enabled.BoolValue)
	{
		DisablePluginEffect();
	}
}