# Object Storage Extra

Parts racks for the workshop in Farming Simulator 25.

You place the racks yourself, lock them together in rows and corners, and tell each board (shelf) exactly what it may hold. Parts from the Advanced Damage System (ADS) mod are then stored on the rack, shown on the boards at their real size, and can be taken back out one exact item at a time.

Version 0.0.2.0 - early version. Multiplayer has not been tested yet.

## What you need

- Farming Simulator 25
- Advanced Damage System (`FS25_AdvancedDamageSystem`) 0.12.0.0 - the racks were built and checked against that version

Without ADS the racks can be placed, but there is nothing to store on them yet. Base game items (net wrap, twine and so on) come later.

## Installing

1. Zip the **contents** of the `FS25_ObjectStorageExtra` folder (so `modDesc.xml` is at the top of the zip) and name the zip `FS25_ObjectStorageExtra.zip`.
2. Put the zip in `Documents\My Games\FarmingSimulator2025\mods`.
3. Switch the mod on for your savegame, together with ADS.

## Keys

All keys can be changed in the game's key settings (on foot, names starting "Rack:").

| Where | Key | What it does |
|---|---|---|
| On foot | Left Shift + L | Start / stop placing racks |
| Placing | Left mouse / Enter | Place the rack where the outline is |
| Placing | Left Alt (tap) | Placing mode: wall + floor, wall only, free |
| Placing | Left Shift (hold) | Snap the outline onto the nearest placed rack |
| Placing | Left Shift + O | Next layout (number of boards) |
| Placing | Left Shift + I | Straight rack / corner rack |
| Placing | Q / E | Turn |
| Placing | Left Shift + K | Remove the nearest rack (empty racks only, it is sold) |
| At a rack | R, part in hand | Put it on the rack |
| At a rack | R, empty hands | List of what is on the rack; pick one and it goes into your hand |
| At a rack | Left Shift + R | Set up what each board accepts |

## Placing racks

- Six layouts: 2 boards (low or high gap), 3 boards, 4 boards (tall gap at the top or at the bottom), 5 boards. Fewer boards means taller gaps.
- Straight racks and a corner piece. Hold Left Shift near a placed rack and the outline snaps onto it.
- A spot is refused when the rack would overlap another rack, or when its standing area would cross another rack's.
- The racks are also in the construction screen (storages). Bought there you always get the 5-board layout.

## Setting up the boards

Left Shift + R at a rack opens the setup screen. A new rack accepts anything on every board.

- Pick the board (board 1 is the bottom one), then click each item through its choices: No, Lizard, Original, Premium, Any brand. Spare parts use Aftermarket / OEM / Premium / Used. Items without brands are No / Yes.
- OK locks the board in. The screen stays open for the next board.
- Items that could never fit the rack are not listed.
- A kind of item cannot be taken away from a board while some of it is still on that board.
- "Floor marker" switches the warning stripes in front of that rack off and on.

## Putting things on, taking things off

The rack picks the board: the first one from the bottom up that is set to take the item and has room for it.

- **By hand:** hold the part in ADS's firm grip, stand at the rack, press R.
- **Drop it in:** set the item down on the floor in front of the rack. Once it lies still it is taken in.
- **By pallet:** set a pallet of ADS parts down in front of the rack. It unpacks onto the boards one item at a time; what the rack cannot take stays on the pallet.

To take something off, stand at the rack with empty hands and press R, then pick a line. An item you have just taken off is not taken straight back in: walk out of the rack's area first.

## What can be stored

Sizes in metres: across the board x front to back x tall. The boards are about 1.96 across and 0.71 deep. The gap above a board is about 0.45 on the 5-board rack and about 0.95 or 1.45 on the layouts with fewer boards.

| Item | Size |
|---|---|
| Air filter, boxed | small 0.40 x 0.17 x 0.13, medium 0.48 x 0.21 x 0.16, large 0.56 x 0.24 x 0.19 |
| Battery | small 0.35 x 0.18 x 0.19, medium 0.42 x 0.21 x 0.23, large 0.49 x 0.25 x 0.27 |
| Tub, 10 litre | 0.17 x 0.34 x 0.48 |
| Tub, 30 litre | 0.35 x 0.43 x 0.60 |
| Spare parts box | small 0.25 x 0.18 x 0.20, medium 0.45 x 0.30 x 0.35, large 0.80 x 0.50 x 0.60 |
| Grease, loose filters, used air filter | small items |

- 10 litre tubs, 30 litre tubs and large spare parts boxes do not fit the 5-board rack. Use a layout with a taller gap.
- A straight rack holds 60 items, a corner rack 120.
- Tools are never stored (grease gun, tool box, air blower, jumper cables and so on).
- Barrel pallets are too big for these racks. A barrel store is planned.

## Adding your own items

The first time the mod runs it writes a template to
`Documents\My Games\FarmingSimulator2025\modSettings\FS25_ObjectStorageExtra\items.xml`.
Items added there appear on the setup screen. The template explains the format. In multiplayer every machine needs the same file.

## Known limits

- Multiplayer is not tested.
- Only ADS items for now.
- The setup screen shows a drawn rack, and the shop picture is a base game one.
- Other mods that use R, Left Shift + R or Left Shift + L / K / O / I on foot may clash.

## Reporting a problem

Please open an issue with what you did step by step, your ADS version, single player or multiplayer, and the `log.txt` copied straight after it happened. Typing `oseDebug` in the game console before repeating the problem adds detailed `[OSE]` lines to the log.
