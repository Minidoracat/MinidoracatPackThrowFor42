<!-- 指南網址：https://steamcommunity.com/sharedfiles/filedetails/?id=3820792446 -->
<!-- Steam guide source (English): the full reference for this mod; the Workshop description only summarizes. Format and sync: pz-family-docs/release.md「完整說明：Steam 指南」 -->
<!-- 標題：📖 Pack & Throw Mod Guide: Packing, Unpacking & Recovery -->
<!-- 摘要：Guide to the Minidoracat Pack & Throw mod: getting empty capsules and Pal Spheres, packing vehicles with capsules, catching and releasing animals with Pal Spheres, throwing to capture, throwing capsules and Press the Button, safehouse protection, cargo and what animals keep, the tooltip and 3D preview, trading vehicles and animals in the Economy Center, plus sandbox options, the admin panel, restoring vehicles and animals and what happens after a crash. -->
=== 🚀 Quick start
[b]繁體中文版：[/b][url=https://steamcommunity.com/sharedfiles/filedetails/?id=3820792412]丟出收納 MOD 完整說明[/url]

The mod on Steam Workshop:
https://steamcommunity.com/sharedfiles/filedetails/?id=3820790323

{{img:capsule-throw.gif}}
[i]Throw a capsule, a puff of smoke, and the vehicle is parked there[/i]
Pack a parked vehicle into a capsule and carry it around. Throw it when you need it, and the vehicle comes back with its mods, condition and cargo. Live animals go into Pal Spheres and are released right next to you.
[olist]
[*] [b]Get empty capsules and Pal Spheres[/b]: from loot, an admin or the Economy Center. See "Getting capsules and Pal Spheres".
[*] [b]Pack a vehicle[/b]: engine off, everyone out, an empty capsule on you. Right-click the vehicle, choose "Pack into Capsule", and pick up the capsule about 10 seconds later. In multiplayer you also need the vehicle's key by default. See "Packing a vehicle".
[*] [b]Throw a capsule[/b]: right-click the loaded capsule in your inventory, choose "Throw Capsule", aim at open ground and left-click when the outline is green. See "Throwing and pressing".
[*] [b]Too heavy to pick up?[/b] Right-click the capsule on the ground, choose "Press the Button", aim at open ground nearby and left-click when the outline is green.
[*] [b]Catch an animal[/b]: with an empty Pal Sphere on you, right-click the animal and choose "Catch in Pal Sphere" in its submenu. If it works, pick up the sphere where the animal stood. See "Catching an animal with a Pal Sphere".
[*] [b]Release an animal[/b]: right-click the loaded Pal Sphere in your inventory and choose "Release: <name>". See "Releasing an animal".
[*] [b]Rather not walk up?[/b] Right-click an empty capsule or Pal Sphere in your inventory and choose "Throw to Capture". See "Throwing to capture".
[/olist]
=== 🧰 Getting capsules and Pal Spheres
{{img:03-lineup-en.jpg}}
[list]
[*] [b]Empty capsules[/b]: in containers at mechanic shops, car supply stores and gas station repair bays. Home garages are off by default.
[*] [b]Empty Pal Spheres[/b]: in barns, pet stores and hunting lockers. Better tiers are rarer.
[*] [b]Loot rates[/b]: servers can toggle each location and tune its weight. See "Sandbox options and defaults".
[*] [b]Crafting[/b]: off by default, see "Crafting" below.
[*] [b]Economy Center[/b]: with Minidoracat Economy installed, admins can sell the empty capsule (item ID [b]MinidoracatPackThrow.Capsule<Type>[/b], for example CapsuleCartoon) or empty Pal Sphere ([b]MinidoracatPackThrow.Sphere<Tier>[/b], for example SphereBasic).
[*] [b]From admins[/b]: with the vanilla item list or the /additem command.
[/list]
[h3]Crafting[/h3]
[list]
[*] [b]The server turns it on[/b]: the admin panel's "Crafting" tab or the sandbox page "Minidoracat Pack & Throw - Crafting" picks "Disabled", "Easy", "Standard" or "Hard" for each capsule type and Pal Sphere tier. All are disabled by default, and the crafting window doesn't list disabled recipes.
[*] [b]Where[/b]: stand next to a table, counter or similar surface, with light. The recipes are in the crafting window's "Pack & Throw" category (the capsule icon in Neat Crafting's left column).
[*] [b]Difficulty[/b]: Easy takes half the time and Hard twice the time. Parts and skills are in the table below.
[*] [b]Pal Spheres go up one tier at a time[/b]: at every difficulty the Pal Sphere is made from parts; each higher tier takes an empty one of the tier below plus more parts, and that sphere is used up.
[*] [b]Tools[/b]: the screwdriver and the pliers are kept; the pliers may wear a little.
[/list]
[table]
[tr][th]Makes[/th][th]Difficulty[/th][th]Parts[/th][th]Tools[/th][th]Skills[/th][/tr]
[tr][td]Empty capsule (same parts for all seven at a difficulty)[/td][td]Easy[/td][td]Car Battery 1 (any charge), Steel Sheet - Small 1, Scrap Electronics 2, Electrical Wire 1, Screws 1[/td][td]Screwdriver[/td][td]Electrical 2[/td][/tr]
[tr][td]Empty capsule[/td][td]Standard[/td][td]Car Battery 1 (any charge), Steel Sheet - Small 1, Scrap Electronics 4, Amplifier 1, Electrical Wire 2, Screws 2[/td][td]Screwdriver, Pliers[/td][td]Electrical 4, Mechanics 2[/td][/tr]
[tr][td]Empty capsule[/td][td]Hard[/td][td]Car Battery 1 (any charge), Steel Sheet - Small 1, Scrap Electronics 8, Amplifier 1, Radio Transmitter 1, Electrical Wire 4, Screws 4[/td][td]Screwdriver, Pliers[/td][td]Electrical 6, Mechanics 4[/td][/tr]
[tr][td]Pal Sphere[/td][td]Easy[/td][td]Baseball, Tennis Ball or Tin Can 1, Scrap Electronics 1, Electrical Wire 1[/td][td]Screwdriver[/td][td]None[/td][/tr]
[tr][td]Pal Sphere[/td][td]Standard[/td][td]Baseball, Tennis Ball or Tin Can 1, Scrap Electronics 2, Electrical Wire 1[/td][td]Screwdriver[/td][td]Electrical 1[/td][/tr]
[tr][td]Pal Sphere[/td][td]Hard[/td][td]Baseball, Tennis Ball or Tin Can 1, Scrap Electronics 4, Electrical Wire 2, Battery 1 (any charge)[/td][td]Screwdriver[/td][td]Electrical 3[/td][/tr]
[tr][td]Mega Sphere[/td][td]Easy[/td][td]Empty Pal Sphere 1, Scrap Electronics 1[/td][td]Screwdriver[/td][td]Electrical 1[/td][/tr]
[tr][td]Mega Sphere[/td][td]Standard[/td][td]Empty Pal Sphere 1, Amplifier 1, Scrap Electronics 2[/td][td]Screwdriver[/td][td]Electrical 3[/td][/tr]
[tr][td]Mega Sphere[/td][td]Hard[/td][td]Empty Pal Sphere 1, Amplifier 1, Radio Receiver 1, Scrap Electronics 4[/td][td]Screwdriver[/td][td]Electrical 5[/td][/tr]
[tr][td]Giga Sphere[/td][td]Easy[/td][td]Empty Mega Sphere 1, Radio Receiver 1, Scrap Electronics 2, Electrical Wire 1[/td][td]Screwdriver[/td][td]Electrical 3[/td][/tr]
[tr][td]Giga Sphere[/td][td]Standard[/td][td]Empty Mega Sphere 1, Radio Receiver 1, Radio Transmitter 1, Scrap Electronics 3, Electrical Wire 1[/td][td]Screwdriver, Pliers[/td][td]Electrical 5[/td][/tr]
[tr][td]Giga Sphere[/td][td]Hard[/td][td]Empty Mega Sphere 1, Radio Receiver 1, Radio Transmitter 1, Motion Sensor 1, Scrap Electronics 6, Electrical Wire 2[/td][td]Screwdriver, Pliers[/td][td]Electrical 7[/td][/tr]
[tr][td]Legendary Sphere[/td][td]Easy[/td][td]Empty Giga Sphere 1, Motion Sensor 1, Scrap Electronics 2, Electrical Wire 1[/td][td]Screwdriver[/td][td]Electrical 5[/td][/tr]
[tr][td]Legendary Sphere[/td][td]Standard[/td][td]Empty Giga Sphere 1, Motion Sensor 1, Amplifier 1, Scrap Electronics 4, Electrical Wire 2[/td][td]Screwdriver, Pliers[/td][td]Electrical 7[/td][/tr]
[tr][td]Legendary Sphere[/td][td]Hard[/td][td]Empty Giga Sphere 1, Motion Sensor 1, Amplifier 1, Radio Transmitter 1, Scrap Electronics 8, Electrical Wire 4[/td][td]Screwdriver, Pliers[/td][td]Electrical 9[/td][/tr]
[/table]
[h3]Seven capsule types[/h3]
{{img:capsule-styles.gif}}
[i]Unpacking smoke, in order: Cartoon, Realistic, Dust, Steam, Sci-Fi, Magic and Shockwave[/i]
[list]
[*] [b]Same function[/b]: only the look, smoke and sounds differ, and nearby players see the same type.
[*] [b]Telling them apart[/b]: the end cap color shows the type, and a loaded capsule adds a patterned band.
[/list]
=== 🧰 Packing a vehicle
{{img:vehicle-pack-en.gif}}
[i]Choose "Pack into Capsule", and about 10 seconds later the capsule drops where the vehicle stood (the wait is cut out)[/i]
[h3]Requirements[/h3]
[list]
[*] [b]How[/b]: right-click a vehicle and choose "Pack into Capsule". If it's grayed out, hover it to see what is missing.
[*] [b]Requirements[/b]:
[list]
[*] Engine off
[*] Nobody inside (in KK's ANCHOR mobile base, nobody in the cabin either)
[*] An empty capsule in your inventory (bags count) of a type an admin has not switched off
[*] Permission to pack this vehicle (see "Who can pack")
[*] The vehicle is not in someone else's safehouse (see "Safehouse protection")
[/list]
[*] [b]Can't be packed[/b]: a vehicle that is towing or being towed, has animals in its trailer, holds a loaded capsule or a Pal Sphere with an animal in it (inside bags counts too), is a Tesla Collection car with a charge cable plugged in, or is KK's ANCHOR mobile base with its cabin still extended.
[*] [b]Choosing a type[/b]: with empty capsules of two or more types, pick one in the submenu.
[/list]
[h3]Who can pack[/h3]
[list]
[*] [b]Vehicles claimed in Another Vehicle Claim System[/b]: you must also be the owner, an AVCS admin, or a faction or safehouse member AVCS allows; the rules below still apply. The claim doesn't move with the capsule, see "Trading vehicles and animals in the Economy Center".
[*] [b]Vehicles claimed in Minidoracat Vehicle Manager[/b]: only the owner and players the owner shared Tow with can pack (a share with everyone never includes Tow).
[*] [b]Admins and claimed vehicles[/b]: must first turn on override in the Admin tab of the fleet window.
[*] [b]Other vehicles[/b] (no Vehicle Manager, or not claimed): the sandbox option "Who can pack vehicles" decides. By default it is anyone with this vehicle's key, in the inventory or in the ignition.
[*] [b]Vehicles that never come with a key[/b] (plain trailers, burnt wrecks): anyone can pack them by default. Livestock and horse trailers still need their key.
[*] [b]Admins and single player[/b]: not limited by this sandbox option, so no key is needed.
[/list]
[h3]Keys[/h3]
[list]
[*] [b]Left in the ignition[/b]: the key goes into the capsule with the vehicle and is back in the ignition after unpacking. Take it out first if you don't want others to drive off.
[*] [b]Capsules packed by older versions carry no key[/b]: it went to the packer's inventory back then.
[/list]
[h3]What is saved[/h3]
[list]
[*] Vehicle type, paint
[*] Every part and its condition (including mods and removed parts)
[*] Fuel, tire pressure, battery
[*] Doors, windows and locks, the key ID, a key left in the ignition
[*] The cargo in every container on the vehicle
[/list]
Vanilla and modded vehicles such as KI5's work the same way.
=== 🧰 Catching an animal with a Pal Sphere
{{img:animal-catch-en.gif}}
[i]Choose "Catch in Pal Sphere" in the animal's submenu, then pick up the sphere where the animal stood about 10 seconds later (the wait is cut out)[/i]
[h3]Four Pal Sphere tiers[/h3]
[list]
[*] [b]The tiers[/b]: Pal Sphere, Mega Sphere, Giga Sphere and Legendary Sphere, in blue, green, yellow and purple.
[*] [b]What differs[/b]: better tiers catch wild animals more easily and are rarer. Everything else is the same.
[*] [b]Capsules and Pal Spheres[/b]: capsules only take vehicles and Pal Spheres only take animals.
[/list]
[h3]Requirements[/h3]
[list]
[*] [b]How[/b]: right-click the animal, open its submenu and choose "Catch in Pal Sphere". If it's grayed out, hover it to see why.
[*] [b]Afterwards[/b]: the Pal Sphere drops where the animal stood. Pick it up before you can release the animal.
[*] [b]Requirements[/b]:
[list]
[*] An empty Pal Sphere in your inventory (bags count) of a tier an admin has not switched off
[*] The server has "Allow catching animals" on
[*] The animal is alive and out in the world (not being carried, not in a hutch or a trailer)
[*] No rope on it (untie it first)
[*] You are not in a vehicle
[*] The animal is not in someone else's safehouse (see "Safehouse protection")
[/list]
[*] [b]Can't be caught[/b]: dead animals and animals on a butcher hook.
[*] [b]Who can catch[/b]: any player, no key or permission needed. Tame or wild, young or grown.
[*] [b]Choosing a tier[/b]: with empty Pal Spheres of two or more tiers, pick one in the submenu. Each tooltip shows the success chance with that tier.
[*] [b]Wild animals run from people they see[/b]: throwing is the easier way to catch them, see "Throwing to capture".
[*] [b]Becomes tame[/b]: a wild animal that can be domesticated (a wild rabbit, for example) becomes tame when caught, just like picking it up in vanilla. Animals that can't, such as deer, stay wild.
[*] [b]Weight[/b]: a loaded Pal Sphere weighs the same as an empty one.
[/list]
[h3]What is kept[/h3]
[list]
[*] Name, breed, sex
[*] Age, size and weight
[*] Health, hunger and thirst, stress
[*] Genes and genetic disorders
[*] Milk, wool
[*] Pregnancy and fertilization, and how far along they are
[/list]
[h3]What is not kept[/h3]
[list]
[*] [b]Time stands still in a Pal Sphere[/b]: a caught animal doesn't grow, get hungry or thirsty, or move along in a pregnancy. It comes out just as it went in.
[*] [b]Vanilla timers restart[/b]: the milking and petting intervals, the eggs laid that day, and breeding cooldowns.
[*] [b]Herd[/b]: which herd a wild animal belonged to is not kept.
[*] [b]Coat pattern (multiplayer)[/b]: vanilla lets each player's game pick the pattern, so after release different players may see different patterns.
[/list]
[h3]Catch chance for wild animals[/h3]
[list]
[*] [b]Wild animals only[/b]: the menu and throwing to capture work the same. Tame animals and vehicles always go in.
[*] [b]The formula[/b]: add up the rows below, at most 100.
[/list]
[table]
[tr][th]Part[/th][th]Default[/th][th]Added when[/th][/tr]
[tr][td]Base chance[/td][td]50[/td][td]Always (sandbox option "Wild catch base chance")[/td][/tr]
[tr][td]Tier bonus[/td][td]+0 / +15 / +30 / +50[/td][td]Pal Sphere / Mega Sphere / Giga Sphere / Legendary Sphere[/td][/tr]
[tr][td]Injured bonus[/td][td]Up to +30[/td][td]In proportion to the health the animal lost; at half health it adds half[/td][/tr]
[tr][td]Young bonus[/td][td]+15[/td][td]The animal is young[/td][/tr]
[tr][td]Unaware bonus[/td][td]+20[/td][td]The animal is not alerted and you are sneaking or behind it[/td][/tr]
[/table]
[list]
[*] [b]Shown before you try[/b]: the menu and capture cursor tooltips show the success chance and its bonuses. The cursor's number is an estimate, and the server decides when the throw lands.
[*] [b]If it breaks free[/b]: the animal stays where it is and the empty Pal Sphere is not used up. After the menu it is still in your inventory, and a thrown one lies where it landed, so you can try again.
[*] [b]Exception[/b]: with "Pal Sphere lost on a failed catch" on (off by default), an animal that breaks free takes the Pal Sphere too. The tooltip says so first.
[*] [b]Changing the numbers[/b]: see "Sandbox options and defaults".
[/list]
=== 🧰 Throwing and pressing
{{img:throw-cursor-en.gif}}
[i]The green outline is the ground the vehicle needs. Left-click to throw, and it unpacks on landing[/i]
[h3]Throwing a capsule[/h3]
[list]
[*] [b]How[/b]: right-click the loaded capsule in your inventory and choose "Throw Capsule". Left-click to throw, right-click to cancel.
[*] [b]Landing spot[/b]: within about 8 tiles of you and in sight. Vehicles can't unpack indoors.
[*] [b]Red outline[/b]: it doesn't fit, with the reason: too far, can't see there, not loaded yet, another vehicle, a person, a tree, no ground to park on, furniture or other objects, a wall or fence, indoors, or the spot is in someone else's safehouse.
[*] [b]Empty capsule back[/b]: by default an empty capsule of the same type goes back into your inventory (sandbox option "Return an empty capsule").
[*] [b]Sound[/b]: doesn't attract zombies by default. Servers can turn that on in the sandbox options.
[/list]
[h3]Vehicles claimed in Vehicle Manager[/h3]
[list]
[*] [b]After unpacking[/b]: the vehicle is reattached to its original claim. The owner and the shared list stay the same, and the old key still opens the doors.
[*] [b]While packed[/b]: the fleet window shows "Claimed - not here right now". The inactivity release still counts, so an owner who stays offline too long loses the claim, just as with a parked vehicle.
[/list]
[h3]Press the Button (capsule on the ground)[/h3]
[list]
[*] [b]When[/b]: the cargo makes the capsule too heavy to pick up.
[*] [b]How[/b]: right-click the capsule on the ground (in the world or the loot window), choose "Press the Button", then pick where the vehicle appears. Left-click to press, right-click to cancel.
[*] [b]Where the vehicle appears[/b]: normally within 3 tiles of the capsule, up to 8 for oversized vehicles.
[*] [b]Beyond 3 tiles[/b]: no wall, window or closed door may stand between the capsule and the spot.
[*] [b]Your character steps outside the outline first[/b]: if there's no path, the button isn't pressed.
[/list]
[h3]Blocked on landing[/h3]
No vehicle appears, and a "No room for the vehicle here" window shows the reason. The vehicle and its cargo are still in the capsule.
[list]
[*] [b]Thrown[/b]: the capsule lies on the landing spot. Press the button there, or pick it up and throw it somewhere clear.
[*] [b]Pressed[/b]: the capsule stays where it is. Pick a clear spot and press again.
[/list]
=== 🧰 Releasing an animal
{{img:animal-release.gif}}
[i]The animal appears right next to you[/i]
[list]
[*] [b]Release[/b]: right-click the loaded Pal Sphere in your inventory (bags count) and choose "Release: <name>". Pal Spheres can't be thrown to release, and one on the ground has no "Press the Button".
[*] [b]Where it appears[/b]: the square you are facing first, then the other squares around you.
[*] [b]One free square is enough[/b]: water, under a vehicle, a tree, no ground or something in the way won't do. Indoors is fine.
[*] [b]It says "no free square next to you"[/b]: none of the eight squares works. The Pal Sphere stays in your inventory, so try somewhere else.
[*] [b]In a vehicle[/b]: not possible, get out first.
[*] [b]Empty Pal Sphere back[/b]: by default an empty Pal Sphere of the same tier goes back into your inventory (sandbox option "Return an empty Pal Sphere").
[/list]
=== 🧰 Throwing to capture
{{img:wild-capture-en.gif}}
[i]A Legendary Sphere thrown at a wild rabbit: the tooltip shows the success chance first, and the loaded sphere stays on the spot[/i]
[h3]How to throw[/h3]
[list]
[*] [b]The menu[/b]: right-click an empty capsule or Pal Sphere in your inventory (bags count) and choose "Throw to Capture". Left-click to throw, right-click to cancel.
[*] [b]Capsules take vehicles, Pal Spheres take animals[/b]: with both at the spot, each takes its own.
[*] [b]Aiming[/b]: within about 8 tiles of you and in sight. The target can be on the square under the cursor or right next to it, and any square of a vehicle's body counts.
[*] [b]Requirements[/b]: the same as from the menu, see "Packing a vehicle" and "Catching an animal with a Pal Sphere".
[*] [b]Why throw[/b]: no walking up and no 10-second wait, which helps with wild animals that run away.
[*] [b]Red outline[/b]: it can't be captured, with the reason. For example no animal or vehicle there, too far, can't see there, an admin switched it off, in someone else's safehouse, or a capsule aimed at an animal.
[/list]
[h3]Missed[/h3]
[list]
[*] [b]The target moved[/b]: the throw misses if, before it lands, the target moves more than a square from where you aimed, dies, is picked up, or someone gets into the vehicle.
[*] [b]A wild animal broke free[/b]: even a hit can fail, see "Catch chance for wild animals" in "Catching an animal with a Pal Sphere".
[*] [b]The one you threw[/b]: normally lies on the landing spot, so pick it up and try again. A Pal Sphere is lost only if a wild animal breaks free and the server has "Pal Sphere lost on a failed catch" on.
[*] [b]Landing spot in someone else's safehouse[/b]: it falls at your feet instead. If you are standing in someone else's safehouse too, it stays in your inventory.
[/list]
=== 🧰 Safehouse protection
{{img:13-safehouse-en.jpg}}
[list]
[*] [b]The rule[/b]: on a multiplayer server, nobody can pack, capture or release a vehicle or an animal in someone else's safehouse. Who is exempt follows vanilla: the safehouse owner and members, staff with the vanilla safehouse permission, and safehouse war time.
[*] [b]Single player[/b]: there are no safehouses, so nothing changes.
[*] [b]Vehicles[/b]: one square of the vehicle or its landing ground inside someone else's safehouse is enough to refuse.
[*] [b]Animals[/b]: the animal's own square counts. A release only uses squares that are not in someone else's safehouse.
[*] [b]Refused before the throw[/b]: the capsule stays in your inventory, and a pressed one stays where it is.
[*] [b]Refused on landing[/b] (rare): a thrown capsule falls at your feet, or stays in your inventory if you are standing in someone else's safehouse too. The vehicle is still in the capsule.
[/list]
=== 🧰 Cargo
[list]
[*] [b]Kept as it was[/b]: water in bottles, items inside bags, blood and dirt on clothes and food freshness are all kept. On unpacking, items go back into their original container.
[*] [b]Original container gone[/b] (the part was removed, for example): items go into another container on the vehicle with room, and the rest lands on the ground next to it.
[*] [b]Weight[/b]: by default the capsule itself plus all of its cargo. If it's too heavy to pick up, use "Press the Button".
[*] [b]Capsules that don't weigh their cargo[/b]: vehicles packed after the server turns "Capsule weight includes cargo" off, where the capsule weighs only itself. Capsules that are already packed don't get lighter, so unpack and pack again to apply it.
[/list]
[h3]Taking cargo out[/h3]
[list]
[*] [b]By default, unpack the vehicle first[/b]: otherwise you get "Unpack the vehicle to get this out". This way a server rollback can't leave a second copy of the cargo.
[*] [b]No putting in[/b]: you can't put anything into a capsule.
[/list]
[h3]When the server allows taking cargo out[/h3]
With the sandbox option "Allow taking cargo out of capsules" on:
[list]
[*] [b]Works directly[/b]: dragging, Take All, eating and drinking. To craft, build, load ammo or use tools and materials from the cargo, take the items out first.
[*] [b]Still locked[/b]: capsules packed in the last 5 seconds or so, and capsules waiting for an admin.
[*] [b]Capsules that don't weigh their cargo[/b]: cargo still comes out only when you unpack the vehicle.
[/list]
=== 🧰 Already-unpacked capsules
[list]
[*] [b]Unpacks only once[/b]: after a normal unpack the loaded capsule is gone.
[*] [b]"This capsule was already unpacked"[/b]: the server rolled back to a save from before the unpack, or an admin already restored the vehicle. If the vehicle is missing, give the capsule number to an admin, who can see where it went.
[*] [b]Cargo still inside[/b]: it is a second copy. Once the server knows the vehicle is in the world, it swaps the capsule for an empty one of the same type.
[*] [b]"This capsule needs an admin"[/b]: give the number to an admin, see "Unconfirmed after a crash".
[/list]
=== 🧰 Tooltip and 3D preview
[h3]Tooltip[/h3]
{{img:10-capsule-tooltip-en.jpg}}
[list]
[*] [b]How[/b]: hover a capsule. For one on the ground, walk closer.
[*] [b]Do you get it back?[/b] The tooltip says whether the empty capsule or Pal Sphere comes back to your inventory after unpacking or release. A warning that says "Single use", "no empty capsule comes back" or "no empty one comes back" means it is used up.
[/list]
[h3]Pal Spheres holding an animal[/h3]
{{img:11-sphere-tooltip-en.jpg}}
[list]
[*] [b]Milk and wool[/b]: only listed when the animal can be milked or has wool.
[*] [b]Pregnancy and fertilization[/b]: as in vanilla, only shown to players with Husbandry level 3 or higher.
[/list]
[h3]3D preview[/h3]
{{img:vehicle-preview-en.gif}}
[i]Drag to turn the vehicle around. The list next to it shows this vehicle's real state[/i]
[list]
[*] [b]Open it[/b]: right-click a loaded capsule and choose "Preview vehicle". Pal Spheres have no preview.
[*] [b]Controls[/b]: left-drag to rotate, right-drag to pan, scroll to zoom, double-click to reset.
[*] [b]It shows the model, not this vehicle[/b]: the 3D view draws the vehicle type's default look with every optional part, not this vehicle's actual paint and parts.
[/list]
=== 🧰 Trading vehicles and animals in the Economy Center
{{img:16-economy-en.jpg}}
[list]
[*] [b]What you can sell[/b]: loaded capsules (cargo included) and loaded Pal Spheres can be listed on the market or put up for auction.
[*] [b]Needs a recent Minidoracat Economy[/b]: older versions refuse loaded capsules.
[*] [b]The buyer gets that very vehicle or animal[/b]: same number, and the cargo or the animal is just as it was when listed.
[*] [b]One per listing[/b]: buy requests can't take them and the shop doesn't buy them.
[*] [b]Not sold[/b]: when the seller cancels or an auction ends without a winner, it comes back unchanged.
[*] [b]Pregnancy[/b]: not shown on the listing.
[/list]
[h3]When listing is refused[/h3]
The item picker says why.
[list]
[*] [b]In the first seconds after packing[/b]: wait a moment, then list it.
[*] [b]Unconfirmed after a crash[/b]: an admin has to settle it first, see "Unconfirmed after a crash".
[*] [b]Cargo the Economy Center can't carry[/b]: for example written paper, mixed liquids, a radio with a disc inside, or more than 300 cargo items. Unpack, take that item out and pack again.
[/list]
[h3]Vehicles claimed in Vehicle Manager[/h3]
[list]
[*] [b]Who can list one[/b]: only the owner. The server needs a recent Vehicle Manager too.
[*] [b]After the sale[/b]: the claim moves to the buyer when they get the capsule. A buyer with no claim slot left gets it released instead, and claims the vehicle after unpacking.
[*] [b]The screen says the claim hasn't moved yet[/b]: the capsule can't be unpacked or listed for now, so try again later.
[/list]
[h3]Vehicles claimed in Another Vehicle Claim System (AVCS)[/h3]
[list]
[*] [b]Selling it or giving it away[/b]: remove the claim in AVCS first, then pack the vehicle.
[*] [b]If you don't[/b]: the claim doesn't move with the capsule. After unpacking, the vehicle still belongs to its original owner, and the new holder may be unable to pack it again.
[/list]
[h3]Cargo exceptions[/h3]
[list]
[*] [b]Weapon attachments[/b]: come off when the capsule is listed and stay in the weapon's container. Items that come with their own parts, such as skateboards from the skateboard mod, keep them.
[*] [b]When cargo can't be rebuilt[/b] (its mod was removed, for example): that delivery doesn't go through. A capsule in the mailbox stays there until it can be rebuilt in full.
[/list]
=== 🧰 Performance
[list]
[*] [b]Packed vehicles are not in the world[/b]: the more vehicles you pack, and the heavier they are (KI5's vehicles, for example), the smoother things get nearby.
[*] [b]What packing can't fix[/b]: vehicles being driven and vehicles that aren't packed cost the same as before. The moment a vehicle is unpacked may hitch briefly.
[/list]
=== ⚙️ Sandbox options and defaults
The options are on the sandbox pages "Minidoracat Pack & Throw", "Minidoracat Pack & Throw - Types", "Minidoracat Pack & Throw - Crafting" and "Minidoracat Pack & Throw - Loot"; the admin panel's "Settings", "Types", "Crafting" and "Loot" tabs edit these same options.
[h3]Minidoracat Pack & Throw[/h3]
[table]
[tr][th]Option[/th][th]Default[/th][th]Notes[/th][/tr]
[tr][td]Return an empty capsule[/td][td]On[/td][td]After a capsule unpacks, an empty capsule of the same type goes back into the thrower's inventory[/td][/tr]
[tr][td]Return an empty Pal Sphere[/td][td]On[/td][td]After a Pal Sphere releases its animal, an empty Pal Sphere of the same tier goes back into your inventory[/td][/tr]
[tr][td]Who can pack vehicles[/td][td]Key holders[/td][td]The key in the inventory or in the ignition; vehicles that never come with a key (plain trailers, burnt wrecks) can be packed by anyone; can be set to "Anyone" or "Admins only"[/td][/tr]
[tr][td]Zombie attraction radius of the capsule sound[/td][td]0 tiles (0–50)[/td][td]0 means the capsule's pop attracts no zombies[/td][/tr]
[tr][td]Allow taking cargo out of capsules[/td][td]Off[/td][td]When on, players can take cargo out of a loaded capsule without unpacking the vehicle, but can't put anything in; a capsule packed in the last ~5 seconds or left unconfirmed by a crash stays locked[/td][/tr]
[tr][td]Capsule weight includes cargo[/td][td]On[/td][td]When on, a capsule holding a vehicle also weighs that vehicle's cargo. Off: vehicles packed from then on keep their cargo in the capsule without its weight, so the capsule weighs only itself; that cargo comes out only when the vehicle is unpacked, even with "Allow taking cargo out of capsules" on. Each capsule keeps the setting it was packed with[/td][/tr]
[tr][td]Allow catching animals[/td][td]On[/td][td]Players can catch live animals in Pal Spheres, from the animal's menu or by throwing; off only stops catching animals, and Pal Spheres already holding one can still release it and be restored by admins[/td][/tr]
[tr][td]Wild catch base chance[/td][td]50 (0–100)[/td][td]Base chance in percent that catching a wild animal works. The final chance is the base plus the Pal Sphere tier bonus and the three bonuses below, at most 100; on a miss the animal breaks free and the Pal Sphere is not used up. 0: wild animals can't be caught (bonuses can't save it); 100: always works. Tame animals and vehicles are not affected[/td][/tr]
[tr][td]Pal Sphere lost on a failed catch[/td][td]Off[/td][td]When on, a wild animal that breaks free on the catch roll also takes the empty Pal Sphere: from the menu it leaves the inventory, a thrown one does not land. Any other miss keeps the Pal Sphere. When on, empty Pal Sphere tooltips show a warning line[/td][/tr]
[tr][td]Injured bonus[/td][td]30 (0–100)[/td][td]Points added to the catch chance of an injured wild animal, in proportion to the health it lost; 0 turns it off[/td][/tr]
[tr][td]Young bonus[/td][td]15 (0–100)[/td][td]Points added to the catch chance of a wild young animal; 0 turns it off[/td][/tr]
[tr][td]Unaware bonus[/td][td]20 (0–100)[/td][td]Points added when the wild animal is not alerted and you are sneaking or behind it; 0 turns it off[/td][/tr]
[tr][td]Days to keep closed records[/td][td]30 days (1–90)[/td][td]Records of capsules that were unpacked, restored or voided are deleted once their last event is older than this; packed and unconfirmed records are always kept[/td][/tr]
[/table]
[list]
[*] [b]Who can pack vehicles[/b]: admins are never limited. With Vehicle Manager installed, claimed vehicles follow it instead (the owner and players with Tow shared) and this option covers unclaimed vehicles.
[/list]
[h3]Minidoracat Pack & Throw - Types[/h3]
[table]
[tr][th]Option[/th][th]Default[/th][th]Notes[/th][/tr]
[tr][td]<Type>: can pack[/td][td]On[/td][td]Off: players can't pack vehicles with this type; loaded ones still throw or unpack with the button, and the empty capsule given back is the same type[/td][/tr]
[tr][td]<Type>: in loot[/td][td]On[/td][td]Whether this empty capsule turns up in loot; never while "can pack" is off[/td][/tr]
[tr][td]<Tier>: can catch[/td][td]On[/td][td]Off: players can't catch animals with this Pal Sphere tier; loaded ones still release their animal, and the empty one given back is the same tier[/td][/tr]
[tr][td]<Tier>: in loot[/td][td]On[/td][td]Whether this empty Pal Sphere turns up at the Pal Sphere loot places; never while "can catch" is off[/td][/tr]
[/table]
[list]
[*] [b]Two per type or tier[/b]: one pair each for the seven capsules (Cartoon, Realistic, Dust, Steam, Sci-Fi, Magic, Shockwave) and for the four Pal Sphere tiers (Pal Sphere, Mega Sphere, Giga Sphere, Legendary Sphere).
[*] [b]Capsule loot shared evenly[/b]: each capsule location's weight is split over the types that are on; the total stays the same.
[*] [b]Pal Sphere loot by rarity[/b]: each Pal Sphere location is split 8:4:2:1 over the tiers that are on.
[/list]
[h3]Minidoracat Pack & Throw - Crafting[/h3]
[table]
[tr][th]Option[/th][th]Default[/th][th]Notes[/th][/tr]
[tr][td]<Type>: crafting difficulty[/td][td]Disabled[/td][td]The crafting recipe of this empty capsule: Disabled, Easy, Standard or Hard; see "Crafting" for the parts. It can't be crafted while its "can pack" is off[/td][/tr]
[tr][td]<Tier>: crafting difficulty[/td][td]Disabled[/td][td]The crafting recipe of this empty Pal Sphere tier, each higher tier from an empty one of the tier below. It can't be crafted while its "can catch" is off[/td][/tr]
[/table]
[list]
[*] [b]Only the picked one shows[/b]: each has three recipes, and players see and find only the picked difficulty; after a change, recipes players added to their favourites need adding again.
[/list]
[h3]Minidoracat Pack & Throw - Loot[/h3]
[table]
[tr][th]Option[/th][th]Default[/th][th]Weight[/th][/tr]
[tr][td]Empty capsules and Pal Spheres appear as loot (master switch)[/td][td]On[/td][td]—[/td][/tr]
[tr][td]Mechanic shops[/td][td]On[/td][td]0.5[/td][/tr]
[tr][td]Car supply stores[/td][td]On[/td][td]0.5[/td][/tr]
[tr][td]Gas station repair bays[/td][td]On[/td][td]0.3[/td][/tr]
[tr][td]Home garages[/td][td]Off[/td][td]0.2[/td][/tr]
[tr][td]Barns (Pal Spheres)[/td][td]On[/td][td]0.4[/td][/tr]
[tr][td]Pet stores (Pal Spheres)[/td][td]On[/td][td]0.4[/td][/tr]
[tr][td]Hunting lockers (Pal Spheres)[/td][td]On[/td][td]0.3[/td][/tr]
[/table]
[list]
[*] [b]Master switch[/b]: when off, none of the seven locations spawn empty capsules or Pal Spheres.
[*] [b]Weights[/b]: 0 to 10, on the same scale as the vanilla loot tables; higher means more often.
[*] [b]When it applies[/b]: only to containers opened for the first time afterwards; containers already searched don't refill. Changes made while the server is running apply to containers opened from then on.
[/list]
=== ⚙️ Admin panel
{{img:14-admin-records-en.jpg}}
[i]Older version shown: there is now a "Crafting" tab between "Types" and "Loot"[/i]
[list]
[*] [b]Opening it[/b]: admins press the Pack & Throw button on the family toolbar. Regular players don't see it.
[*] [b]Hiding the button[/b]: it can be hidden in the options.
[/list]
[h3]Records[/h3]
[list]
[*] [b]Search[/b]: by capsule number or player name, and you can filter by state.
[*] [b]Select a record[/b]: see its timeline, cargo list, recorded spot, and when and where the capsule was last seen.
[*] [b]Go to the recorded spot[/b]: teleports you next to the record's location, so you can check on site whether the vehicle is there.
[*] [b]Go to the last sighting[/b]: teleports you to where the server last saw the capsule (on a player, on the ground, in a container or in a vehicle). When a player says a capsule is lost, start looking there.
[*] [b]When "last seen" updates[/b]: all the time for capsules on players and on the ground near them. One in a container or vehicle updates only when someone opens that container, and who took it afterwards is not known.
[*] [b]Not seen for 7 days[/b]: packed capsules nobody has been near for over 7 days. They may be forgotten somewhere or lost.
[*] [b]Server log[/b]: every pack, unpack, refusal, restore and verdict is written there too.
[/list]
[h3]Settings, Types, Crafting and Loot[/h3]
[list]
[*] [b]What they change[/b]: the same values as in "Sandbox options and defaults", effective as soon as you press "Apply". You need the right to change sandbox settings.
[*] [b]Preview[/b] (Types tab): throws a capsule of that type beside you, seen by you only. It works before you press "Apply" too.
[*] [b]List...[/b] (Types tab): with Minidoracat Economy installed, opens a product draft for that empty capsule or Pal Sphere in the Economy Center, where you set the price. One already on sale is skipped.
[*] [b]Recipe details[/b] (Crafting tab): hover a difficulty to see its parts, tools and skills.
[/list]
=== ⚙️ Restoring a vehicle or an animal
[list]
[*] [b]When[/b]: the capsule is gone (lost by the player, removed by a cleanup mod, or this mod was removed and reinstalled), or a server rollback made the vehicle disappear.
[*] [b]When a player dies[/b]: the capsule stays on the body or on the ground; if it can be found, there's nothing to restore.
[/list]
[h3]How to restore[/h3]
{{img:15-admin-restore-en.jpg}}
[i]Older version shown, without the "Crafting" tab. Restoring works the same way[/i]
[olist]
[*] Select the capsule in the records, press "Go to the recorded spot" and check whether the vehicle is there.
[*] Press "Restore vehicle". The white frame on the ground is where the vehicle was last packed or unpacked.
[*] Move the mouse to where the vehicle should go. Green means it fits. Clicking the white frame restores it at the recorded spot.
[*] Left-click and confirm. Right-click cancels.
[/olist]
No white frame means you are too far away, so use "Go to the recorded spot" first. Records that are unconfirmed after a crash need "I checked on site" ticked first.
[h3]Restore rules[/h3]
[list]
[*] [b]The cargo doesn't come back[/b]: the record lists the cargo types and counts. Whether to hand anything out is up to the admin, and you can leave a note (for example "replaced the water bottles").
[*] [b]Still have the original capsule? Try "Press the Button" first[/b]: after a restore the original capsule stops working, and any cargo left inside can't be taken out.
[*] [b]Refused if the vehicle exists[/b]: the server only finds vehicles that are loaded nearby, so check on site first.
[*] [b]Not while trading[/b]: if the capsule is listed or up for auction, the seller cancels the listing first, or the auction ends.
[*] [b]Sold, but the claim hasn't moved to the buyer yet[/b]: it can be restored, and the vehicle comes back claimed by the seller.
[*] [b]Someone else's safehouse[/b]: you can't restore onto a spot there. Admins with the vanilla safehouse permission are exempt.
[/list]
[h3]Restoring an animal[/h3]
[list]
[*] [b]How[/b]: select the Pal Sphere's record and press "Restore animal". It works like restoring a vehicle and needs just one free square, see "Releasing an animal".
[*] [b]Refused if the animal exists[/b]: the server only finds loaded animals, so check on site first.
[/list]
=== ⚙️ Unconfirmed after a crash
[list]
[*] [b]How it happens[/b]: if the server crashes within about 5 seconds of a pack or unpack, the record shows as "Unconfirmed (crash)" after the restart.
[*] [b]What the player sees[/b]: the capsule can't be unpacked for now and says "This capsule needs an admin".
[/list]
[h3]Deciding[/h3]
Select the record, check on site, tick "I checked on site", then press:
[list]
[*] [b]Car is there, close[/b]: the vehicle is in the world. A pack record is voided (the original vehicle is still there); an unpack record stays as it is.
[*] [b]Car is gone[/b]: a pack record can be restored as usual; an unpack record goes back to packed, so the player throws the capsule again and gets both the vehicle and the cargo back. If the server can find the vehicle, "Car is gone" is refused.
[/list]
[h3]Extra cargo[/h3]
[list]
[*] [b]Confirmed saved[/b]: if the vehicle has been unpacked too, the server clears the extra cargo out of that capsule and swaps it for an empty one.
[*] [b]Unconfirmed is left alone[/b]: the cargo inside may be the only copy.
[/list]
[h3]Rolled-back saves[/h3]
[list]
[*] [b]Back on hold[/b]: when the server goes back to a save from before an unpack and the vehicle can't be found nearby, the record goes back to "Unconfirmed (crash)". The capsule and its cargo are left alone.
[*] [b]The vehicle really isn't there[/b]: press "Car is gone", so the player throws the capsule again.
[*] [b]The vehicle is there[/b]: press "Car is there, close"; the extra cargo is cleared afterwards.
[/list]
=== ⚙️ Recommended setup
[list]
[*] [b]With Minidoracat Cleaner[/b]: add the seven loaded capsules holding vehicles and the four loaded Pal Spheres holding animals to its "Protected item list" sandbox option so they are never cleaned up from the ground: [b]MinidoracatPackThrow.LoadedCapsuleCartoon[/b], LoadedCapsuleReal, LoadedCapsuleDust, LoadedCapsuleSteam, LoadedCapsuleSciFi, LoadedCapsuleMagic, LoadedCapsuleShock, and [b]MinidoracatPackThrow.LoadedSphereBasic[/b], LoadedSphereMega, LoadedSphereGiga and LoadedSphereLegend (each with the MinidoracatPackThrow. prefix).
[*] [b]Other ground-cleanup mods[/b]: please exclude these eleven items there too.
[*] [b]The world save alone isn't enough.[/b] Without the records, packed vehicles and animals can't be restored. Stop the server or exit the game. Under your data directory (Zomboid by default), check both [b]Lua/MinidoracatPackThrow/[/b] (42.22) and [b]mod_storage/minidoracatpackthrowfor42/MinidoracatPackThrow/[/b] (new writes from 42.23 on). The new location takes precedence for each filename, but unchanged files may still exist only in the old location.
[*] [b]Back up together.[/b] Look for MP_<server> (e.g. MP_coop) or SP_<mode>_<save> in single player. Check the actual folder names. Copy each existing world folder in full, keeping the two paths separate, along with the world save, settings and related trade data.
[*] [b]Restore together.[/b] Archive the current data first. Restore one complete backup to an empty location, preserving its layout. Don't merge folders or delete new files: older records may reappear. Restart twice and check IDs, states and history in the admin panel. Stop and investigate any mismatch. To downgrade, use the complete pre-upgrade backup.
[/list]
=== ⚠️ Known limitations
[list]
[*] [b]"Timed action instant"[/b]: with this admin power on, packing, catching, pressing and releasing finish at once, and a thrown capsule has no throwing animation.
[*] [b]"This server has no such vehicle type"[/b]: its vehicle mod was removed, so the capsule can't unpack. It works again once the vehicle mod is back.
[*] [b]Names[/b]: "Type: vehicle" or "Tier: animal" appears once the inventory or loot window lists the item. The Economy Center puts the vehicle or animal name on the second line.
[*] [b]After unpacking[/b]: this mod doesn't track the vehicle. Use Vehicle Manager for owners and locations.
[/list]
=== ❓ FAQ
[h3]Removing this mod?[/h3]
[list]
[*] Release every vehicle from its capsule and every animal from its Pal Sphere first, then remove it. Capsules and Pal Spheres that are still loaded disappear along with what they hold.
[*] The server records remain, so if you reinstall the mod later, admins can restore the vehicles and animals from the admin panel, but not the vehicles' cargo.
[/list]
[h3]My capsule is gone. What now?[/h3]
[list]
[*] Check bodies, the ground and the vehicle containers first.
[*] If it's really gone, give an admin the capsule number (shown in the tooltip or dialog) or your name.
[*] The admin can see where the capsule went and restore the vehicle (the cargo doesn't come back). See "Restoring a vehicle or an animal".
[/list]
[h3]I can't pick up the capsule?[/h3]
[list]
[*] The cargo is too heavy. Right-click the capsule on the ground, choose "Press the Button", aim at open ground nearby and left-click when the outline is green.
[*] Servers can turn off the sandbox option "Capsule weight includes cargo". Capsules packed after that weigh only themselves.
[/list]
[h3]I threw it and no vehicle appeared?[/h3]
[list]
[*] The spot was blocked when it landed, and the capsule is lying there. See "Blocked on landing" in "Throwing and pressing".
[/list]
[h3]Can I make capsules or Pal Spheres myself?[/h3]
[list]
[*] Crafting is off by default and the server has to turn it on. Parts and skills are under "Crafting" in "Getting capsules and Pal Spheres".
[/list]
[h3]Can I pack someone else's vehicle?[/h3]
[list]
[*] A vehicle claimed in Vehicle Manager: only if the owner shared Tow with you.
[*] A vehicle claimed in Another Vehicle Claim System: only if its settings allow you, and the server's own packing rules still apply.
[*] Other vehicles depend on the server. By default you can if you have the vehicle's key. See "Who can pack" in "Packing a vehicle".
[/list]
[h3]Why can't I catch this animal?[/h3]
[list]
[*] Hover the option and read the reason in the tooltip. The requirements are in "Catching an animal with a Pal Sphere".
[*] "An admin switched off packing animals": the server has "Allow catching animals" off.
[*] "An admin switched off catching wild animals": the server set "Wild catch base chance" to 0.
[/list]
[h3]How do I catch wild animals more easily?[/h3]
[list]
[*] Use a better Pal Sphere, or go for an injured or young animal.
[*] Strike while it hasn't noticed you: sneak, or get behind it.
[/list]
[h3]Do animals grow or get hungry inside a Pal Sphere?[/h3]
[list]
[*] No, time stands still inside. See "What is not kept" in "Catching an animal with a Pal Sphere".
[*] A wild animal that became tame when caught starts getting hungry and thirsty after release, like one picked up in vanilla (vanilla wild animals never get hungry or thirsty).
[/list]
[h3]Does it work with Project Viewpoint?[/h3]
[list]
[*] Yes, tested in single player with Project Viewpoint 0.1.7.
[*] In the 3D view you don't see the capsule fly or its smoke. Sounds and the flash still work.
[*] The menu you get when aiming at a vehicle has no "Pack into Capsule", so use "Throw to Capture" from your inventory.
[/list]
[h3]What happens to capsules after a server crash?[/h3]
[list]
[*] Mostly nothing.
[*] If the crash came within a few seconds of a pack or unpack, an admin has to confirm it. See "Unconfirmed after a crash".
[/list]
[h3]Do the records keep growing?[/h3]
[list]
[*] Closed records are deleted after 30 days by default (sandbox option, 1–90 days). Packed records and records awaiting confirmation after a crash are kept.
[*] Each location holds up to 513 record and index files per world. After an upgrade, both locations may contain files.
[/list]
[h3]Is it safe in multiplayer?[/h3]
[list]
[*] Packing, unpacking and restoring are all validated by the server.
[*] The vehicle data lives only on the server, and the capsule itself only carries its name.
[/list]
=== 💬 Feedback
[list]
[*] [b][url=https://github.com/Minidoracat/MinidoracatPackThrowFor42/issues]GitHub Issues[/url][/b]
[*] [b][url=https://discord.gg/Gur2V67]Discord[/url][/b]
[*] [b]Please include[/b]:
[list]
[*] your game version
[*] your mod list
[*] the vehicle or animal
[*] what happened (packing or unpacking, single player or multiplayer, and the capsule number from any dialog)
[/list]
[*] [b]Translation issues[/b]: please report them too.
[/list]
