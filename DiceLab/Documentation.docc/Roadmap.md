# Roadmap

Milestone plan. Each milestone ends in a buildable, commit-worthy state.

## Done

- **M0 — Forensics.** Both ancestors verified building on Xcode 26; spec
  extracted (2–3 dice, tap/impulse roll, contact sound + haptics, rest
  detection with face-up reading).
- **M1 — SwiftUI shell.** `@main` → `RollView` → `SceneView` rendering a
  controller-owned `SCNScene` (camera + lighting only).
- **M2 — Physics world.** Chamfered-box dice, static walls, `SCNFloor`,
  `PhysicsCategory` masks, randomized impulses on `roll()`.
- **M3 — Outcome.** Rest detection via `SCNSceneRendererDelegate`, face-up
  reading (`boxUpIndex` ported GLK→`simd`), `RollResult` published; first
  Swift Testing coverage on the pure math.
- **M4 — Feel.** `CHHapticEngine` transients scaled by `collisionImpulse`;
  contact audio.
- **M5 — Looks.** Runtime-drawn pip face textures with geometry-derived
  material mapping, PBR materials, lighting/shadow tuning.
- **M6 — App features.** Settings sheet (dice count, ivory/onyx skin,
  haptics, camera-control — discharges TD-3), shake-to-roll, roll history.
- **M7 — RealityKit port.** `DiceTable` protocol, generic `RollScreen`
  chrome, `RealityView` + `PhysicsBodyComponent`/`CollisionComponent`,
  velocity-defined rest, per-body CCD; engine picker in settings.
  Deployment floor moved to iOS 18 (`RealityView`); discharges `TD-1`.

- **M8a — Feel parity + feedback split.** RealityKit `Toss` retuned ~3×
  (real-time gravity needs velocity-carrying impulses), explicit damping,
  livelier restitution; SceneKit's deprecated `collisionImpulse` (always 0
  on current SDKs) replaced by a closing-speed estimate; haptics and sound
  become two toggles; `-impulseLog` dev flag measures rolls.
- **M8b — Appearance model.** `Appearance`/`Theme`/`CodableColor` in
  `Model/` — the `CubeMaterialSettings` surface generalized (die/felt
  colors, finish channels, felt photo via `FeltImageStore`, lighting
  presets); per-engine translation incl. clearcoat; `settings.skin`
  migrates; `rollID` hardened to `Mutex` (contact/renderer read it
  off-main).

- **M8c — Appearance editor.** `AppearanceEditor` with live per-engine die
  preview (controller-owned preview worlds whose lights share the table's
  names, so the lighting picker previews lighting), edit-flips-to-custom
  binding, felt `PhotosPicker` behind a generation counter for stale
  imports, lighting presets; `AVSpeechSynthesizer` speaks settled results,
  keyed on `lastRoll.id` so repeat outcomes still announce; `-appearanceeditor`
  dev flag for preview QA. (PR #10)
- **M9a — Hygiene.** `SCNFloor`→box (the FloorPass spams every frame even
  at `reflectivity = 0`, and the box gives the felt a real UV surface);
  `DiceTable` gains `@MainActor` (discharges TD-9 — a non-isolated
  protocol can't be safely witnessed by actor-isolated classes);
  `TextureResource.init(image:)` replaces the deprecated `generate(from:)`;
  default dice count 3→2 matching the legacy `NumberOfDice` default;
  settings-persistence audit tests. (PR #11)
- **M9b — Camera fit.** Shared engine-free math in `Model/CameraFit.swift`
  (bounding sphere → fit distance from FOV and viewport aspect); damped
  per-frame glide toward one target that flips home↔fitted on a dice-speed
  gate; `fitConverged` latch hands the camera back to orbit once the
  settled pose arrives. Walls became faintly visible glass (legacy was
  `.clear` — fully invisible). Hard-won RealityKit finding: gating
  `realityViewCameraControls` on `isRolling` recreates `RealityView`
  mid-roll and wedges the render graph — the orbit gate must stay static.
  Review also caught: the distance cap must cover the *full* volume
  diagonal (lopsided clusters center the sphere off-origin), the SceneKit
  far plane needed raising past the retreat distance, and `dt` must be
  capped for render pauses. Discharges TD-8, records TD-10. (PR #12)
- **M9c — History panel + sheet anatomy.** `.ultraThinMaterial` panel
  replaces the chip strip: quarter-screen collapsed, tap-to-expand toward
  the safe area, `settings.history` toggle, `rowTint` scaffold for future
  per-player colors. Sheet detents (`.medium`/`.large`) moved onto the
  `.sheet` itself; the editor's preview is pinned above the form — the
  device log's `Picker: invalid selection` spam was also fixed here
  (`Theme.Kind`, a payload-free selection). (PR #13)

- **M9d — Appearance II.** Material controls sealed unless
  `theme.kind == .custom`; per-part emission (face + pip color/intensity —
  the packed texture carries tint ratios, the material scalar carries the
  peak); backdrop channel: procedural equirect presets or a photo via the
  felt's `PhotosPicker` pattern (`FeltImageStore` → `UserImageStore`).
  SceneKit takes the backdrop as `scene.background` +
  `lightingEnvironment`; RealityKit has no scene backdrop — an inside-out
  `UnlitMaterial` dome (`faceCulling = .front`) plus a
  `VirtualEnvironmentProbeComponent` built async from the equirect image.
  Engine findings recorded in Design.md: `EmissiveColor(color:texture:)`
  adds a flat wash — bind `init(texture:)` alone; a photo is LDR, so the
  probe lights without HDR range. Review caught: style picks must retire
  the photo, mid-flight photo imports must not resurrect `.custom`,
  failed conversion must drop the stale probe, the die preview needs the
  same environment, and backdrop rebuilds must dedupe. (PR #15)

- **M9e — Localization prep.** `Localizable.xcstrings` + compiler
  extraction (`SWIFT_EMIT_LOC_STRINGS`/`LOCALIZATION_PREFERS_STRING_CATALOGS`
  — XcodeGen emits neither). Literals extract for free; the diff routed
  what the compiler can't see: runtime-built text took `String(localized:)`
  dotted keys (banner/history equations, spoken result, dice-count
  stepper), enum labels moved off `rawValue.capitalized` onto model
  `title`s, `sliderRow` takes `LocalizedStringKey`. Speech localizes with
  the UI; per-locale voice pinning stays with voice-roll. Verified
  exhaustively: extracted keys ≡ catalog entries, both directions. (PR #17)

- **1.0 (1) — publish.** Post-M9e feedback cycle (TestFlight #28 pace ×
  viscosity dynamics, #32 sound volume + iPad haptics gating, #31
  `-engine` capture-run flag), full ru localization (72-key catalog with
  plural variations for the dice count), en-GB + ru storefront
  listings, PrivacyInfo + export-compliance plist bits, Liquid Glass
  `.icon` package. Archived from `release/1.0`, build 1 uploaded
  2026-10-06 → **VALID**, submitted to TestFlight external review.
  `MARKETING_VERSION: "1.0"`.

- **M10 — second die shape (d20).** `DieShape` picker beside the count
  stepper, one shape per table; `Icosahedron` carries the geometry,
  `DieFace` resolves any shape's up-face by nearest normal. Per-engine
  meshes, colliders, and material maps stay in the controllers: SceneKit
  builds a 20-element `SCNGeometry` with a convex-hull physics shape,
  RealityKit a `perFace` `MeshDescriptor` with a generated convex
  collider. Face textures draw numerals (underlined 6/9) instead of
  pips. (PR #37)
  `MARKETING_VERSION: "1.1"`.

- **M11 — Camera floor.** The orbit can't dip under the felt: one shared `CameraOrbit.floorDegrees` (10°). Both engines drop their stock camera controls — `.allowsCameraControl` on SceneKit, `realityViewCameraControls(.orbit)` on RealityKit — for a shared `DragGesture`/`MagnifyGesture` driving `CameraOrbit.Pose` (azimuth / elevation / radius about the fitted cluster center), engine-free and unit-tested. Discharges TD-10, discharges TD-12. (PRs #42, #43; device check #44)
  `MARKETING_VERSION: "1.2"`.

- **M12 — Felt reflection.** One dial, `Appearance.felt.reflectivity` (0…1, lenient-decoded like the other channels; a "Reflection" slider in the editor's Table section), translated per engine. SceneKit: the dial picks the geometry — `SCNFloor` with `reflectivity` above zero, the thin box at zero — because TD-4's FloorPass spam turned out to be a *zero* problem: re-measured at 152 lines per 10 s at `reflectivity = 0`, silent at 0.5. `SCNFloor` UVs repeat every 100 world units (measured offscreen), so a photo felt tiles at the box's density on either geometry. RealityKit has no planar reflection: unlit mirrored copies of the dice drawn over the opaque felt at the dial's alpha through a post-pass `ModelSortGroup` (`MirrorPose` in `Model/`, unit-tested; copies cull front faces because the mirror scale flips winding), IBL sheen rejected. `-orbit <deg>` dev flag parks the camera obliquely — a straight-down camera hides a floor reflection under the die that casts it. Records TD-13. (PR #45)
  `MARKETING_VERSION: "1.2"`.

- **M13 — Glass dice.** `DieAppearance.translucency` (0…1, lenient-decoded;
  presets stay opaque; "Translucency" slider; `-translucency` dev flag).
  One face texture carries all three bindings: body α = color α ×
  (1 − t), ink keeps the pip color's α. SceneKit binds it as
  `transparent.contents` with
  `isDoubleSided` + `transparencyMode = .dualLayer` (`.aOne` A/B'd — dual
  layer sorts the two faces independently); RealityKit binds the same
  split as a grayscale map under `blending = .transparent` with
  `faceCulling = .none` — its opacity sampler reads a color channel, not
  the image's alpha (measured). Emission rides both blend paths; the RealityKit
  mirror composite gained translucency in `MirrorInk`'s key. Refraction
  investigated and deferred to TD-14 — neither engine's material shader
  can read the framebuffer cheaply. Sim-verified at t = 0 / 0.6 / 1.0 on
  both engines; `fresnelExponent` considered and left out (inert under
  `.physicallyBased`). Discharges the emission half of TD-13. (PR #47)
  `MARKETING_VERSION: "1.3"`.

- **M14 — Device-pass polish.** Four open debts discharged in one batch
  after the PavP device pass. TD-16 — a repeated total that never spoke — was
  never the synthesizer: SwiftUI deferred `onChange` delivery 141 s on
  device until an unrelated update committed, so speech moved onto a
  synchronous `DiceTable.onRollSettled` publish-path callback, the
  utterance delegate's one-deep `pending` slot kept for settles landing
  mid-speech (PRs #49, #50). TD-15 — die colors pin alpha to 1 at decode
  and in the editor (`supportsOpacity: false` plus a pinning binding), so
  the Translucency dial is the only glass channel (PR #51). TD-5 — both
  engines publish on a shared `SettleTimeout` elapsed ceiling (15 s at
  pace 1, pace-scaled and floored; `-settleTimeout` shadows it for smoke
  runs) when their own rest signal never lands; the pass also grew the
  DEBUG-only `dicelab://` channel (`roll`/`state`/`pace`/`settleTimeout`/
  `engine`) the device pass drove (PR #52). TD-17 — the settings die
  preview stages the same shot on both engines: matched 40° framing, a
  ground slab under a shadow-casting key, the resolved backdrop reaching
  the preview world, clipped to a circle (PR #55). Records TD-18 (the
  silent knock was Bluetooth routing, not a bug) and logs TD-19/TD-20.
  `MARKETING_VERSION: "1.3"`.

- **M15 — Device-pass round 2.** The two debts M14 logged open, closed.
  TD-19 — at slow paces the camera fit chased creeping dice for seconds:
  the target was the live bounding box, so `fitConverged`'s epsilon test
  ran against a moving destination and the damped glide wrote every
  frame. `CameraFit.Gate` (shared, unit-tested) now freezes the box at
  the arm edge for a static destination; a `reflight` band (2× `speed`)
  releases it on genuine re-acceleration, distance derives per-frame
  from the selected extents so rotation can't strand a stale zoom, and
  `armDelay` (0.5 s below `speed`) keeps the camera from catching dice
  mid-roll at slow pace; the live box retakes once `isRolling` clears — resting dice make it
  static, so the rest cluster frames exactly and `orbitPivot` records
  the settled center. SceneKit's `cameraEnRoute` keeps frames alive
  until latch: a settled-but-unlatched fit could otherwise sleep the
  event-driven view with `fitConverged` unset (PR #59). TD-20 — a
  settled die's contacting edge z-fought the felt, the shimmer reading
  through M13's translucent body: only the *drawn* felt top drops
  `Bounds.feltDrop` (~0.5 mm after the device pass — deep enough to
  also absorb brief impact penetration) under the physics contact
  plane —
  SceneKit's `feltSurface` child offsets, RealityKit's felt splits into
  the same anchor + surface shape, and the mirror plane moves to the
  drawn surface so copies can't z-fight their dice either; the collider
  keeps `floorY`, so rest feel is untouched. A device re-check of the
  shimmer is still owed (PR #58). `MARKETING_VERSION: "1.3"`.

## Next

Open learning surface: device-time haptic/tuning pass, scripted camera
moments (would revisit TD-3's default-on toggle), a second skin family,
or RealityKit-vs-SceneKit performance measurement. Voice-trigger design
(Speech framework, permissions, per-locale grammar).
