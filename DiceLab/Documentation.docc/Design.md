# Design

Decisions that shaped DiceLab, one per section: the decision, why, and the
alternative rejected. Authoritative over code comments when they disagree.

## Architecture: four-layer MVC

`App/` composes (`DiceLabApp`, `@main`, injects shared objects), `Features/Roll/`
holds the dice-table screen (`RollScreen` — engine-agnostic chrome — plus one
thin view per engine and the two controllers), `Model/` holds domain value
types.

`DiceLabApp` composes `WindowRoot` — a per-window view, not a full
`RootView` layer — and the engine `switch` is the whole top-level
branch inside it. `Model/` holds `DieFace` (pure face-up math on
`simd` quaternions), `RollResult`, `DiceTable` (the engine contract) and
`DiceEngine` — engine-free, which is what let M7 be a controller-level swap.

## The scene lives in the controller

`DiceTableController` (`@Observable`) owns the `SCNScene`; `RollView` renders it
through `SceneView`.

- *Why:* a physics world is domain state, not view state. `@State` in a view
  dies with the view's *identity* — sheets, navigation, conditional display can
  all re-identity a view and reset the world mid-roll. `@State` also tracks the
  property, not the object, so nothing inside a scene could publish anyway.
  Apple's "Managing user interface state" doc draws exactly this line.
- *Rejected:* `@State var scene = SCNScene()` in `RollView` — survives struct
  recreation but couples world lifetime to view identity, and blocks publishing.
- *Rule of thumb this encodes:* `SceneView` is the view; `SCNScene` is the model.

## SceneView, not UIViewRepresentable

`SceneView` (SwiftUI's native SceneKit bridge, iOS 14+) already covers what we
need: scene injection, renderer delegate, antialiasing, camera control.

- *Rejected for now:* wrapping `SCNView` in `UIViewRepresentable` — the escape
  hatch for `SCNView`-only APIs (custom gestures, overlays). If a milestone needs
  one, only `RollView` changes.
- *Still not needed after M11:* the camera floor is a SwiftUI `DragGesture`/`MagnifyGesture` on the `SceneView`, interpreted by the controller — nothing reaches into `SCNView` at all. (The first ship did reach `SCNView.defaultCameraController` through the renderer-delegate callback; the device check retired that path, see *Camera floor*.)

## SceneKit first, RealityKit later — then both

- *Why:* we inherited working physics tuning (impulse values, rest detection,
  face-up reading) and SceneKit's scene-graph API was the gentler on-ramp. The
  M7 port then taught ECS-vs-scene-graph by contrast — the strongest single
  lesson in the project, see "Two engines, one table" below.
- *Resolution:* M7 landed — both engines ship side by side behind `DiceTable`,
  SceneKit remains the default. `TD-1` discharged: the deprecation risk is now
  a user-selectable switch, not a rewrite hanging over the project.
- *Deployment floor moved to iOS 18:* `RealityView` is iOS 18+ on iOS (the
  iOS 17 alternative — `UIViewRepresentable` around `ARView` — is a dead-end
  API). The floor rose for exactly this reason.

## Port, don't copy — what the ancestors got wrong

Deliberate divergences from `DiceRollDemo`/`RollingDice`, each a bug class the
old code carried:

- **Physics masks are named.** Old code wrote `node.categoryBitMask = 1`
  (render-only mask, dead code for physics) while contacts worked by accident
  of defaults: `die.physicsBody.contactTestBitMask = 1` ANDed against the walls'
  default body category. `PhysicsCategory` makes the three masks explicit.
- **Walls are static, not kinematic.** Kinematic is for code-moved objects;
  static is the correct (and cheaper) type for immovable geometry.
- **Bounds are boxes, not oriented planes.** The ancestors computed an
  arbitrary-normal plane orientation via GLK matrices (`reposition`); our
  bounds are axis-aligned, so `reposition`'s math earns nothing here. But a
  box collider is finite where a plane is not: dice take ~24 units/s of
  impulse (body mass is 1.0, measured), so bounds are 4 units thick
  (`DiceTableController.Bounds`), and `roll()` clears velocity before each
  impulse — bounded speed is what makes the margin real. `timeStep` is
  halved as a second line of defense.
- **Impulses are randomized per die.** Burke applied the same fixed torque
  `(1, 2, -1, 1)` to every die, correlating their rolls.
- **Haptics estimate impulse from closing speed.** `collisionImpulse` is
  deprecated and returns 0 on current SDKs (measured: 121 contacts, all
  zero) — the ancestors' `penetrationDistance` scaling now reads as a
  workaround for this dead API. The estimate is |Δv·n|, the closing speed
  along the contact normal read inside `didBegin` before the solver
  resolves, scaled for mass-1 dice. RealityKit's `CollisionEvents.Began`
  still reports a true impulse in N·s. `CHHapticEngine` synthesizes the
  audio knock in the same pattern, replacing undocumented `AudioServices`
  system-sound IDs — and haptic taps vs. knock are separate user toggles,
  because hardware without a Taptic Engine can still play audio.

## Face textures are generated, and the mapping is measured

`SCNBox` exposes one geometry element; its six material slots map to
contiguous triangle groups inside it — measured order `+Z, +X, −Z, −X, +Y,
−Y`. The d20's custom geometry gives each of its twenty faces its own
element, so `materials[i]` lands on face `i` directly. Either way,
`DieFaceTexture.materialAxes` derives each slot's outward direction from
vertex data (mean position = normal direction) rather than hardcoding an
order, and `DieFace.value(facing:)` resolves the nearest table normal —
nearest-normal replaced the M5 axis quantization when the d20 arrived, and
for the cube the two coincide. Textures are `UIGraphicsImageRenderer`-drawn
— no assets: pips for the cube, bold numerals for the d20 with the
real-die underline under 6 and 9. Each triangle face samples a shared UV
template — the equilateral triangle inscribed in the image's center
circle, apex up — which bounds the numeral inside its incircle; each
engine maps the template's image-space v to its own texture convention.
The drawn images cache per ink as main-actor state — the controllers
build dice there anyway, and the parallel test runner is what exposed
the plain static dictionary as a data race.

- *Deferred to M6:* the ancestors' alternate skin and a style switcher —
  that is settings UI, not material work. `SCNShaderModifier` stays out of
  scope until PBR proves insufficient.
- *Confirmed at runtime:* `SCNBox(chamferRadius:)` produces identical
  triangle layout, so the derivation survives the tumble-friendly chamfer.
- *Confirmed at runtime:* `SCNGeometryElement` indices must be `Int32`:
  `[Int]` stores 8-byte indices Metal can't use — the element renders
  nothing while its physics still works (the test suite pins the width
  now).
- *Confirmed at runtime:* SceneKit samples the template's v unflipped
  (v-down, like UIKit draws); RealityKit's `MeshDescriptor` runs v up,
  so its mesh flips v on the way in — 6/9 underlines land below the
  digit on both engines.

## Settings live in the controller, persisted by it

M6 adds dice count, skin, haptics, and camera-control toggles. They live on
`DiceTableController` — not `@AppStorage` in a view — because they shape the
scene, which is controller state (same argument as scene ownership). Each
is a stored property with `didSet`: persist to `UserDefaults`, apply to the
world (`respawnDice`, `applyAppearance`, haptic gates). `SettingsView`
binds through `@Bindable` and holds zero state itself. State lives in
deliberately distinct kinds: `DiceLabApp`'s `@State` controllers — app-root
object ownership, Apple's documented pattern for keeping a reference type
alive — `WindowRoot.engine` (`@AppStorage`, picks which controller exists),
and `WindowRoot.showingSettings` — `@State` on the per-window root view,
bound into `RollScreen`, because the sheet must outlive the screen that
opened it (and a flag on `App` itself would be shared by every window).

- *Consequence:* changing `dieCount` rebuilds the dice. `respawnDice` bumps
  `rollID` and clears `isRolling`/`lastRoll`, so a settle task queued for
  the discarded dice can never publish a result for dice that no longer
  exist — the same stale-publish class Devin caught in M3, handled the
  same way. `dieShape` rides the same path — respawn rebuilds the
  appearance-editor preview in the new shape too.
- *TD-3 discharged:* camera control is now a user toggle, default on — this
  is a learning toy, free orbiting is a feature. M9b's scripted fit shares
  the camera with it by time-slicing, not by disabling the gesture (see
  "Scripted camera fit").

## Appearance is an engine-agnostic model, translated per engine

M8 replaces the two-value `DieSkin` enum with `Theme`/`Appearance` in
`Model/` — the `CubeMaterialSettings` idea (preset + custom themes holding
die colors and a table surface) generalized to everything the finish
channels can express: face/pip colors, roughness, metalness, clearcoat,
felt color-or-photo, lighting preset. All of it is Codable value types with
no framework colors (`CodableColor` bridges at the consumers), so `Model/`
stays engine-free — the rule that made the M7 port a controller swap.

Each controller translates the model into its own material vocabulary:
`SCNMaterial` properties (`clearCoat` included — polished resin reads
lacquered, not printed) vs `PhysicallyBasedMaterial` scalar parameters;
both engines' matte felt is a thin box (`SCNFloor` spawned a `FloorPass`
reflection pass it never wired up — logged every frame at
`reflectivity = 0`; M12 found the pass goes quiet the moment it is
used, see "Felt reflection"), so `diffuse` vs `baseColor` compare on
equal geometry; omni/ambient intensities vs directional/point intensities. The *model* is identical; the *numbers*
inside `applyLighting` never port, same lesson as physics constants.

- **Migration:** `settings.skin` resolves once into the matching preset; the
  richer `settings.theme` JSON wins thereafter.
- **Editing semantics (legacy):** choosing a preset fills the fields;
  touching any field flips the theme to `.custom` carrying a full copy. In
  `AppearanceEditor` that rule *is* the binding — a `Binding<Appearance>`
  whose setter writes `theme = .custom(...)`, so no separate "make custom"
  affordance exists.
- **The editor previews live, per engine.** Each controller owns a second,
  one-die world (`previewScene`/`previewRoot`, plus `previewDie`) that
  `applyAppearance` re-materials alongside the table; each engine view
  builds the widget — `SceneView` with `.rendersContinuously` driving an
  `SCNAction` spin, or a second `RealityView` whose `SceneEvents.Update`
  subscription spins the entity. Same ownership story as the table: the
  world is controller state, the view only renders it. The preview die is
  a statue — `makeDie` minus physics on SceneKit, a bare `ModelEntity` on
  RealityKit. Both worlds stage the same shot so the die reads identically
  on either engine (TD-17): a 40° camera at matched elevation and die
  angular size, a dark ground slab under the tumble, a shadow-casting key
  light, and the resolved backdrop reaching the preview — SceneKit's
  `scene.background`, RealityKit's dome + probe. The slabs aren't
  luminance-matched — RealityKit's PBR floor answers the preview IBL
  probe's ambient where SceneKit's diffuse/omni path doesn't, reading
  ~2× brighter — accepted as engine character, not tuned to a match.
- **Speech is view-layer feedback.** `SpeechController` wraps
  `AVSpeechSynthesizer`; `RollScreen` feeds it from `DiceTable`'s
  `onRollSettled` — a synchronous publish-path callback, not `onChange`:
  delivery lagged a publish by 141 s on device until an unrelated update
  committed (TD-16). The controllers never hear about the synthesizer, and
  `settings.speech` is `@AppStorage` like `settings.engine`: a setting
  the scene doesn't touch doesn't belong on the controller. Utterances
  serialize through the synthesizer's delegate: a settle during speech
  parks the newest result in a one-deep `pending` slot, released on
  `didFinish`/`didCancel` — `stopSpeaking` + an immediate `speak` drops
  the second utterance.

M9d grows the model by the two channels presets couldn't express —
emission and backdrop — and *seals* the presets: the material dials now
exist only under `.custom`, because a slider that silently mutates
"Ivory" lies about what a preset is. Choosing Custom snapshots the
preset's fields first; the footer says so. Both new payloads decode
leniently (`decodeIfPresent` + defaults), so an M8c-era `settings.theme`
JSON still loads.

- **Emission is packed, not per-part.** One channel must express both
  "glowing pips on a dark body" and its inverse. The face texture
  carries each part's tint × intensity ÷ peak (the *ratio*); the
  material's scalar intensity carries the peak (the *magnitude*).
  `texture × intensity` reconstructs each side — the only way both
  directions fit one emission channel. `EmissionAppearance.maxIntensity`
  caps the peak so a stored value can't outrange the runtime.
- **Backdrop doubles as light — differently per engine.** SceneKit:
  `scene.background` draws the image behind the felt and
  `lightingEnvironment` feeds it to PBR shading — two scene properties.
  RealityKit has no scene-level backdrop: the visible backdrop is an
  inside-out unlit sphere (`faceCulling = .front`, no mirrored-scale
  hack), and the light is a `VirtualEnvironmentProbeComponent` built
  async (equirect → cube `TextureResource` → `EnvironmentResource`,
  generation-guarded like the photo imports). The dome never disables:
  with no image it renders plain opaque black, because a disabled dome
  leaves `RealityView` transparent where the felt doesn't reach — a
  white screen, not a scene. A user photo is LDR — it
  lights on both engines, but carries none of the over-range dynamic
  range a real `.hdr` probe has. The asymmetry is the *mechanism*, not
  the quality ceiling.
- **`EmissiveColor` adds, not tints.** RealityKit's
  `init(color:texture:)` renders `color` as a flat emission term on top
  of the texture — measured on simulator: `color: .white` whites out the
  whole face. The working binding is `init(texture:)` alone. SceneKit's
  `emission.contents` takes the image with no such trap.
- **User images share one store.** `UserImageStore` (née
  `FeltImageStore`) writes to Documents keyed by channel (`felt`,
  `backdrop`); the model keeps only `usesImage` + `revision` — a
  replaced photo differs only by revision, and each async `PhotosPicker`
  import is generation-guarded per channel as felt's was.

## Shake-to-roll rides the responder chain

SwiftUI has no shake gesture, and `UIDevice.deviceDidShakeNotification` only
posts when *nothing* consumed `motionEnded` — depending on that is fragile.
`ShakeDetector` is an invisible `UIView` that claims first responder:
motion events walk the responder chain (object graph, not hit-testing), so
zero size and no visuals are fine. This is the one place the
`UIViewRepresentable` escape hatch earns its keep.

## Two engines, one table — what the port actually taught

M7 put both engines behind `DiceTable` (`Model/DiceTable.swift`): one protocol
for everything a view may observe or toggle. `RollScreen<Table: DiceTable>`
holds all chrome; `SceneKitRollView`/`RealityRollView` are ~20-line shims that
only differ in the scene widget. The engine picker lives in Settings, written
to `settings.engine` — the one piece of app-level state, because it selects
which controller *exists*. Both controllers read the same `settings.*` keys,
so dice count/skin/haptics survive an engine switch.

The port's real findings, SceneKit → RealityKit:

- **Ownership inverts.** `DiceTableController` owns the `SCNScene` and views
  render it. RealityKit owns the container: `RealityView`'s content closure
  runs once, receives `content.camera = .virtual` (the iOS default is
  world-tracking AR), the entity graph, and the two event subscriptions.
  The controller keeps mutating entities imperatively afterward.
- **Rest is a definition, not a flag.** SceneKit hands you
  `physicsBody.isResting`; RealityKit exposes only velocity, read through
  `PhysicsMotionComponent` on a per-frame `SceneEvents.Update`. Ours:
  |v| < 2 cm/s and |ω| < 0.3 rad/s sustained 15 frames. Honest bookkeeping —
  and it survives an engine swap. Either signal can still hold false
  forever — `isResting` never flips on a wall-wedged die, and
  micro-bounces keep resetting RealityKit's frame count (TD-5) — so the
  publish path also fires on a shared elapsed-time ceiling,
  `SettleTimeout.seconds` (15 s at pace 1, `-settleTimeout` shadows it),
  whichever lands first. In DEBUG builds the `dicelab://settleTimeout/<s>`
  debug URL rewrites the same override on a running app — the next settle
  check uses the new deadline immediately; Release has neither the scheme
  nor the handler. The stamp is `systemUptime`, not `Date` — a
  wall-clock correction mid-roll can't move the deadline. The ceiling
  scales by pace — honest settle wall-time is ~1/pace on both engines,
  so a fixed ceiling would fire
  mid-roll at the slowest dial settings — floored at
  `SettleTimeout.minPace` so the unclamped `-pace` flag can't divide by
  zero. A timeout publish reports the faces as they lie, possibly
  mid-tumble: the guard exists for wedges, not for pacing.
- **CCD exists on RealityKit.** `isContinuousCollisionDetectionEnabled` is
  the per-body tunneling guard SceneKit withholds (the API exists but is
  sphere-shapes-only). It is a mitigation, not a guarantee: the discrete
  check runs once per rendered frame, and a ~6 m/s toss covers ~0.10 m at
  60 fps — 0.20 if the rate dips to 30 — past a 0.04 m slab in one step.
  Collider `thickness` is therefore 0.24 on every bound; each inner face
  stays put because positions ride on `thickness/2`, so the margin costs
  nothing to look at. SceneKit's margin is structural instead — `timeStep`
  is fixed at 1/120 s regardless of frame rate.
- **Physics tuning never ports.** Meters vs SceneKit units (÷100), real-time
  gravity vs `physicsWorld.speed = 3`, gram-scale masses vs mass 1.0. The
  impulse *shape* ported; every constant was re-tuned — and re-tuned again
  on device feedback: real-time gravity needs the velocity to carry the
  drama (SceneKit's speed multiplier makes gentle impulses read violent), so
  `Toss` roughly tripled and restitution/damping were made explicit. Measured
  on simulator: ~2.2 s settle with ~48 contacts vs SceneKit's ~3.3 s. Haptics
  needed a per-engine `maxImpulse` (15 vs 0.12 — picked from `-impulseLog`
  output, which prints each roll's contact count and impulse max/mean).
- **Impulses need `ModelEntity`.** `applyLinearImpulse`/`applyAngularImpulse`
  hang off `HasPhysicsBody` — bare `Entity` doesn't conform. In SceneKit any
  node takes a body; in ECS the *capability* is a type-level fact.
- **Isolation converged.** Both controllers and the `DiceTable` protocol
  itself are `@MainActor` — the contract's only callers are views, so the
  annotation makes the truth checkable (and silences the conformance
  warning Swift 6 promotes to an error). The SceneKit controller still has
  a foreign thread to defend against: SceneKit fires the physics-contact
  and renderer callbacks on the render queue, so those two methods are
  `nonisolated`, and the only controller state they touch off-main is the
  `Mutex` (rollID *and* `rolling` live inside it — a plain `isRolling`
  read would race the same way). `didBegin` additionally samples the
  `SCNPhysicsContact` it was handed — velocities along the contact normal,
  valid for the callback's duration — then everything hops to main. RealityKit has no foreign thread — scene events
  pump on main, `MeshResource` included.
- **The measured-mapping rule held.** `generateBox(splitFaces: true)` gives
  one `MeshResource.Part` per face; each part's vertex centroid is its face
  normal — the same centroid trick that decoded `SCNBox`'s index buffer in
  M5. Pips still can't disagree with `DieFace.up`.
- **Invisible bounds got simpler.** No `isHidden` — an entity without a
  `ModelComponent` renders nothing. Physics is a component, not a node type.

*Verified end to end:* a `-autoroll` launch argument drives
throw→settle→publish without manual tapping — on both engines the banner and
history agree with the pips on the felt.

## Scripted camera fit — M9b's moving lens

Dice settling near the walls used to rest half-off-screen (TD-8). The fix
reframes instead of widening the FOV — bigger FOV fits the bounds but
shrinks the dice, and the dice are the content.

- **Fit = translation + orientation recovery, never re-aiming.** The
  camera slides along its fixed view axis to `center + axis·d` where `d`
  comes from the cluster's *bounding box* — per-axis x/z half-extents,
  each charged against its own half-FOV (`Model/CameraFit.swift` —
  engine-free, unit-tested; horizontal FOV is derived from the viewport
  aspect the view feeds in). The earlier bounding *sphere* forced the
  widest span to fit the narrower FOV axis: a line-shaped pair paid for
  empty radius and dice landed tiny. Orientation damps back to the
  captured home pose, so a between-rolls orbit unwinds on the next roll
  — without `lookAt`, which has a gimbal edge looking straight down.
- **One damped target, no animation phases.** Per frame the target flips:
  dice fast → home pose; dice slow or settled → fitted pose; next roll →
  home again. An exponential damp toward the moving target turns those
  flips into the "one animation eases into another" the ask described —
  there is no animation object at all.
- **The speed gate is measured, shared, and banded.** `SCNPhysicsBody.velocity`
  reads zero outside the solver's own callbacks — observed (0,0,0) through a
  visibly flying roll — so SceneKit's `fastest` comes from presentation-position
  deltas ÷ simulated dt (`dt × physicsWorld.speed`, which keeps `Fit.speed`
  calibrated in solver units); RealityKit reads a real `linearVelocity`.
  Both feed the same engine-free `CameraFit.Gate` (`Model/`, unit-tested):
  `sawFlight` proves the dice really flew and `armed` latches only after
  they stay below `speed` for `armDelay` (0.5 s wall-clock — device pass:
  arming the instant they dipped read as the camera catching dice
  mid-roll at slow pace) — a die hovering at the threshold must not flap
  the target home↔fitted
  mid-flight (the "unstable" regression this fixed) — while `reflight`
  (2× `speed`) is the only release, for genuine re-acceleration: collisions
  can't create speed, but a fall re-feeds gravity past the creep band, and a
  frozen target would otherwise frame empty felt until settle.
- **The fitted target freezes at the arm edge (TD-19).** While `isRolling`
  and armed, the box the camera aims at is the snapshot the gate took when
  the dice slowed — not the live bounding box, which kept moving under
  creeping dice so `fitConverged`'s epsilon test chased a moving target and
  the damped glide wrote every frame (pace 0.25 stretched that phase ~4×,
  reading as visual spurts). Once `isRolling` clears the live box is the
  target again: resting dice make it static, the correction to the true
  rest cluster is one small damped ease, and `orbitPivot` records the
  settled center. The freeze snapshots the box's center *and extents* —
  the fitted distance still derives per-frame, so a mid-roll rotation
  can't strand a stale zoom. Rejected: holding the arm-time snapshot
  through settle — post-arm drift would leave the cluster slightly
  off-center and the orbit pivot stale.
- **`fitConverged` latches.** Once the settled pose is within epsilon
  *and* `isRolling` cleared (dice may still drift under the settle gate),
  the fit snaps the remainder and stops writing — the camera belongs to
  the user's orbit until `roll()` or a dice respawn clears the latch.
  Without the latch every orbit gesture would fight a per-frame write.
- **SceneKit only draws when asked — keep asking until the latch.**
  `SCNView` is event-driven: physics motion dirties frames during the
  roll, but the instant every die rests the pump sleeps — mid-glide,
  before the damped fit converges (and `fitConverged` never latches, so
  the half-finished fit still rubber-bands the next orbit). While the
  fit is unlatched the delegate calls `setNeedsDisplay()` each frame —
  one dirty flag per frame keeps the glide alive and lets the view idle
  cleanly after convergence. RealityKit's `update` fires continuously,
  so it never had the hole.
- **Do not gate the scene view on `isRolling`.** Flipping
  `realityViewCameraControls` (or `SceneView`'s `options`) mid-roll
  rebuilds the view — and `RealityView` wedges its render graph on
  rebuild mid-render (`Requested framebuffer 1 is invalid`, permanent
  blank; TD-10). `SceneView` survives it but keeps its gate static all
  the same: ownership is time-sliced inside the controllers. M11 took
  RealityKit's orbit out of the view tree altogether — a gesture the
  controller interprets, so there is nothing left to flip (see "Camera
  floor").
- **NaN transforms are unrecoverable.** `simd_slerp` between identical
  quaternions divides by `sin(0)` → NaN orientation → blank frame
  *forever* (NaN+x=NaN). `CameraFit.damp` short-circuits identical quats,
  and both engines snap a non-finite camera back to the home pose. A
  0/0 viewport aspect is guarded the same way.
- **Walls are invisible again — structurally.** M9b's translucent glass
  (faint `SCNMaterial`, unlit RealityKit panels flush on the colliders)
  reverted to renderless bounds — the ask was bounds the eye can't find.
  The first attempt reached for `isHidden`, and it measured *wrong*:
  hidden nodes' static bodies don't collide on current SDKs — dice
  escaped through every face and fell off the felt's edge, confirmed by
  `-boundsProbe` on simulator and device. The working recipe carries no
  rendering at all: SceneKit nodes have *no geometry* (the body gets an
  explicit `SCNPhysicsShape` instead of deriving one), RealityKit
  colliders carry no `ModelComponent`. Invisibility by construction —
  nothing to regress, nothing to draw.
- **The felt outgrew the table.** Both engines keep collision at
  `Bounds.span` but draw the *visual* surface far past it: SceneKit a
  500-unit box (the fitted camera can't retreat past `Fit.volumeRadius`
  ≈ 90, so the rim never enters frame — or, once the reflection dial is
  up, an `SCNFloor` with no rim at all), RealityKit a 20 m mesh whose rim
  sits behind the 4 m backdrop dome — an opaque wall between the camera
  and the edge. A photo felt tiles via a UV scale instead of stretching
  (`contentsTransform` / `textureCoordinateTransform.scale`).

## Roll history is a session record, not a log

`history` holds the last 20 `RollResult`s (cleared when `dieCount` changes —
a result from a different dice set is meaningless). M9c replaced the
horizontal chip strip with `HistoryPanel` — an `.ultraThinMaterial` panel
above the Roll button, capped at a quarter of the screen collapsed and
expandable toward the safe area by tapping its header. Optional via
`settings.history` (`@AppStorage` — chrome visibility is view-layer state,
not scene state), and hidden entirely while the history is empty. The
header's close button writes the same key — off without a Settings
round-trip, and the toggle stays in sync. Rows key
by `RollResult.id` — identical totals are still distinct rolls — and carry
a `rowTint` scaffold: today it returns nil, later a settings-driven
per-player color maps each roll to the player who threw it.

## Strings flow through one catalog

M9e added `Resources/Localizable.xcstrings` — Xcode's String Catalog —
with `SWIFT_EMIT_LOC_STRINGS`/`LOCALIZATION_PREFERS_STRING_CATALOGS` set
in `project.yml` (XcodeGen doesn't set them itself). English and Russian
ship with 1.0 — the ru pass validated the funnel's premise (adding a
locale was pure data: 72 keys localized without a code audit, with
`settings.dieCount`'s `variations.plural` block living in the same JSON
— one/few/many/other per Russian plural rules). XcodeGen also needs
`options.knownRegions: [en, Base, ru]` set in `project.yml` for
`-exportLocalizations` and Xcode's UI to see the catalog's locales
(undocumented in XcodeGen's ProjectSpec but works on 2.46.0; compiled
`ru.lproj` lands in the `.app` either way).

- **Literal keys by default.** `Text("Roll")` extracts the literal as its
  own key — self-documenting and free. Dotted keys (`roll.equation`,
  `history.equation`, `settings.dieCount`, `speech.result`,
  `speech.plus`) exist where the default is fragile: runtime-built text
  (a joined `String` renders *verbatim*, invisible to extraction) and
  interpolations whose key shouldn't die if the English wording moves.
  `settings.dieCount` keeps the bare "Count: %lld" — English shows no
  noun — but the numeric substitution lets a future locale add plural
  variations without a code change.
- **Speech goes through the same catalog.** `SpeechController` resolves
  "N plus M equals T" via the `speech.*` keys, so a translated string
  reads aloud in that language and `AVSpeechUtterance`'s default voice
  follows the resolved locale. Pinning voices per locale is the deferred
  voice-roll milestone's design question — extracting now means the
  spoken string already sits where translation tooling sees it.
- **Enum display names are model properties.** `LightingPreset.title`/
  `BackdropPreset.title` return `String(localized:)` — Foundation-only,
  so `Model/` stays engine-free; the old `rawValue.capitalized` label
  could never reach the catalog. `DiceEngine.title` is the deliberate
  exception: "SceneKit"/"RealityKit" are brand nouns Apple's own
  localizations keep Latin.
- **Pass-through params take `LocalizedStringKey`, not `String`.**
  `sliderRow(_ title:)` forwards to `LabeledContent`; typed `String`, the
  call-site literal would compile to a verbatim value and extract
  nothing. The Key type is what keeps the literal catalog-reachable.

## Where state lives, after M7

- `WindowRoot.engine` — `@AppStorage("settings.engine")`, the app-level
  choice of which controller exists. Plus two `@State` controllers — the
  documented Apple pattern for root-owned reference objects. A `-engine`
  launch argument (`DevFlags.engineOverride`) shadows it for the process
  lifetime without writing it back — capture runs need a deterministic
  renderer, and the persisted key would otherwise win — and while the
  override is live the Settings picker shows the forced engine, disabled.
- Per-controller settings (`dieCount`, `dieShape`, `theme`, `haptics`,
  `sound`, `cameraControl`, `cameraFit`, `dynamics`) — controller
  `didSet` → `UserDefaults`, shared keys across engines.
- `settings.speech` — `@AppStorage` on `RollScreen`/`SettingsView`:
  view-layer feedback reads a view-layer key (same slot as `engine`).
- `WindowRoot.showingSettings` — `@State` on the per-window root view,
  bound into `RollScreen`: an engine swap destroys the roll screen, and
  a sheet presented from the dying view would force-dismiss inside the
  same transaction that mounts the new scene view — TD-10's
  neighborhood. The flag can't sit on `App` — `@State` there is shared
  by every `WindowGroup` instance, so one flag would open the sheet in
  all windows. `speech` stays `@State` on the screen — a service object
  that must outlive rebuilds.

## Pace × viscosity — two dials, two engines

Issues #25/#26 asked for the physics levers; the answer that shipped is a
single shared pair — `RollDynamics` (`Model/`, engine-free): `pace`
(0.25…2, default 1.0) × `viscosity` (0…2, default 0), Codable+clamped like
`Appearance`, persisted to `settings.dynamics`. The ranges were
0.5…1.5/0…1 at first ship; TestFlight testers wanted more headroom, so
the axes widened while the gains stayed per-unit — a stored 1.0 still
feels exactly like the old 1.0. The *educational* point is
that the dials are orthogonal **only because both are defined in
simulation space**:

- **Pace** scales simulated time — pure playback. A 24 u/s impulse stays
  24 u/s in the solver at any pace; it just arrives sooner.
- **Viscosity** bleeds velocity in sim-space — a different throw at any
  pace. Normalizing it to wall time instead would make the pace slider
  secretly retune the physics, and the axes would stop being independent.

The same model lands on different hardware per engine:

| | SceneKit | RealityKit |
|---|---|---|
| pace | `physicsWorld.speed = 3 × pace` | `CMTimebase.rate = pace` on `PhysicsSimulationComponent.clock` |
| viscosity | `damping`/`angularDamping` = 0.1 + 0.25·v | `linearDamping`/`angularDamping` = 0.05 + 0.35·v |

The asymmetries are the lesson. SceneKit's old `speed = 3` had quietly
*already* been accelerating Bullet's per-sim-second damping — pace and
viscosity were entangled before there were dials; the explicit baseline
(0.1 = Bullet's implicit default, now named) preserves it. RealityKit's
gain is larger because its baseline is smaller and meter-scale makes weak
damping nearly invisible. RealityKit got its pace lever from iOS 18:
`PhysicsSimulationComponent` on `root` (the component belongs on the
*parent* of physics bodies) carries a `CMTimebase` sourced on the host
clock — `CMTimebaseSetRate` rewrites it live, mid-roll. Measured on
simulator (`-autoroll -impulseLog -pace N`): settle wall-time tracks
roughly 1/rate — rate 0.25 settles in ~2.5–3.2 s vs ~1.6 s at baseline,
rate 4 in ~0.7 s. The response is monotonic but clearly sub-linear, so the
solver likely clamps per-frame dt; across the dial's widened 0.25–2
window the effect is gentler than the theory but unmistakable.

What each engine's settle machinery does with pace is different by
construction: Bullet's ~2-sim-second deactivation means a 0.5× pace
*doubles* the real-time settle floor (intended — slow motion is slow),
while RealityKit's 15-frame velocity detector is pace-invariant because
its thresholds are velocities, not durations. Camera fit needed nothing:
SceneKit's speed gate already divides by `world.speed`, and RealityKit's
is a velocity threshold. For timing runs a transient `-pace` launch
override (`DevFlags`) shadows the stored dial — unclamped, so stress tests
can push past the UI range to probe wall-thickness and settle margins.

## Two shapes, one `DieFace`

M10 adds a second die shape — the d20 icosahedron — chosen once per
table like `dieCount`, never per die (a mixed-shape throw would make
the reported totals incomparable). The model stays engine-neutral:
`Icosahedron` is pure data — twelve unit-circumradius vertices (cyclic
permutations of (0, ±1, ±φ)) and twenty face triples wound
counter-clockwise seen from outside — and the face normals are
*computed* from them, not typed. The twenty normals are the dual
dodecahedron's vertex directions: (±1, ±1, ±1)/√3 plus cyclic
permutations of (0, ±φ, ±1/φ) — measured, and pinned by test. The face
list is ordered in antipodal pairs (2k opposes 2k + 1), the same
adjacency the cube table uses, so the d20 values pair to sum 21 the
way cube pairs sum to 7. The value table also follows the two other
conventions real d20s use: the five faces meeting at every vertex sum
to 52 or 53 — 5 × 10.5 is the ideal integers can't hit — and no two
edge-adjacent faces carry consecutive values. Fairness doesn't need
any of this (a regular icosahedron lands on every face equally); it
keeps the die from reading as a spindown, where the high numbers
cluster around one vertex — the first table did exactly that, and the
screenshots caught it.

`DieFace` generalizes from six axes to a per-shape table:
`axes(for:)` feeds one resolver — `value(facing:shape:)`, the largest
dot product over the shape's normals. For the cube the nearest of the
six axes *is* the old dominant-axis quantization, so the quantizer
disappeared rather than growing a second table; `up(of:shape:)` is the
same math as before, resolving world +Y into body space.

Sizing keeps the shapes visually comparable rather than dimensionally
equal: the d20's circumradius is 2 SceneKit units (0.02 m in
RealityKit), which puts face-to-face at ≈3.2 against the cube's 3,
while vertex-to-vertex is 4 — still under the cube's 5.2 diagonal that
spawn spacing and camera fit already accommodate. Almost: at six dice
the row's 3.2-unit x spacing is tighter than the shape's ~3.4 x
footprint (half-extent 2φ/√(1+φ²) ≈ 1.70), and the ±10 wall can't
widen it — so a multi-die d20 row zig-zags ±2 units in z (0.02 m in
RealityKit), putting neighbours √(3.2² + 4²) ≈ 5.1 apart, past the
4-unit diameter in any orientation; a lone die stays centered and the
cube's row is unchanged. Physics gets explicit convex-hull shapes per
engine (`SCNPhysicsShape` `.convexHull`, `ShapeResource.generateConvex`)
because a custom geometry's derived default shape is not a documented
guarantee; the box keeps its `shape: nil` path untouched.

One caveat deferred to a device pass: the haptics `maxImpulse`
constants were tuned on the cube's contact-impulse distribution, and
twenty smaller faces will land differently. `-impulseLog` already
gathers the data a recalibration needs.

## Camera floor — the orbit stays above the felt

M11's ask was one sentence — the orbit must never dip under the felt — and after one false start both engines answer it the same way: a SwiftUI gesture the controller interprets, because both stock camera controls turned out to be sealed boxes (RealityKit's by design, SceneKit's on device). One number is shared, `CameraOrbit.floorDegrees` (10°, in `Model/`): the lowest elevation the camera may reach above its pivot's horizontal plane.

- **Both engines run the same custom gesture, for the same reason — the stock controls are sealed.** The milestone's first ship had SceneKit keep `.allowsCameraControl` and configure `SCNCameraController.minimumVerticalAngle`/`maximumVerticalAngle` from the renderer-delegate hop. The spike said it worked. The spike was lying — its drags were driven programmatically through `defaultCameraController.beginInteraction`/`continueInteraction`, which do honor the limits. On PavP (iPhone 16 Pro, iOS 26.6.2) a real-finger drag through SwiftUI's `SceneView` takes a different path and reaches elev **−79°** regardless of the limit set a frame earlier. A per-frame clamp written to `cameraNode.simdPosition` from the delegate fights whatever drives the pose and alternates frames — the camera visibly jitters at the boundary and still escapes to y=−39. So SceneKit joined RealityKit on a `DragGesture` + `MagnifyGesture` interpreting `CameraOrbit.Pose`, options emptied (`SceneView(options: [])`), and `CameraOrbit`'s clamp enforces the floor from the only side both engines control: our write.
- **The shape, once, for both engines.** `CameraOrbit.Pose` carries azimuth, elevation, radius about a pivot — engine-free in `Model/` and unit-tested. `orbit(by:)` applies a drag's point-deltas (0.2°/pt, measured on the stock RealityKit `.orbit`), `dolly(by:)` scales the radius with a pinch's cumulative magnification ratio. Both guard on `cameraControlEnabled && (fitConverged || !cameraFitEnabled)` so drags don't fight the fit's per-frame writes mid-roll. The pivot is the fitted cluster center, recorded when the fit latches, and the home look-at before — so a between-rolls orbit circles the dice, where the stock control (RealityKit) or the controller's scene-sphere retarget (SceneKit) circled the table's origin two units under the felt. Deltas come from `@GestureState.updating`, which SwiftUI resets when a gesture ends *or is cancelled* — a controller-side baseline would survive a cancelled drag and throw the next.
- **TD-10 discharged by construction.** The gestures attach unconditionally; the guard lives in the handler, not in the view tree. No scene-view option or control modifier flips on a setting or a roll, so neither view is rebuilt mid-render, and an orbit during a roll is ignored instead of tugging against the fit.
- **The orbit *does* re-aim; the fit does not.** `look(at:)` runs on every orbit event, re-pointing the camera at `orbitPivot`. "Never re-aiming" is the scripted fit's rule about its own writes; the user's hand may turn the camera.
- **The ceiling is 89° on both engines for one reason.** A turntable's basis degenerates at the pole: `look(at:)` has no up vector straight down. Only the fit parks the camera at 90°, writing orientation directly.
- **Inertia is not re-implemented.** SceneKit's stock controller had free inertia; dropping `.allowsCameraControl` dropped it with everything else. The next roll's fit resets the camera anyway, and a decaying angular velocity is a small addition if the feel asks for it.
- **The spike's shape, after.** A spike measures what its driver reaches, and a programmatic driver reaches a different code path than a finger. The next camera spike (if any) drives SceneKit's `SceneView` through XCUITest **on device**, not LLDB on simulator — AXe and XCUITest both failed to drive the simulator's SCNView during this spike, so "the LLDB path tells the same story the finger will" was wishful: a different driver reaches a different mechanism, and the only trustworthy signal is a device finger.
- **`-cameraLog` is the measuring stick.** It prints the camera's elevation about its pivot and the lowest height seen so far — the device check's evidence, as `-impulseLog` is for haptics.
- **Device check, both engines (PavP, iPhone 16 Pro, iOS 26.6.2, `main` at `cb00878`).** The drill per engine: drag to the floor and sweep along it, reverse, pinch, roll, orbit again. SceneKit: `minElev=10.0°` through a 70° azimuth sweep, `minY=−1.918` about the fitted cluster `(0.25, −6.34, −0.77)` at the fit's `r=25.4`; the first upward delta lifts to 10.1° with no dead zone; pinch clamps at `r=8.000`, where the floor puts the camera at `y=−4.95` — three units above the felt (`floorY=−8`), lower than at `r=25.4` because the floor is an angle about the pivot's plane, not a height; the roll's fit re-parks at `elev=90.0°` over the new cluster and the next drag resumes from the 89° ceiling. RealityKit, the same story in meters: `minElev=10.0°`, `minY=−0.032` about `(0.00, −0.06, −0.05)` (felt at `−0.08`), reverse immediate, pinch `r=0.183…0.509`, pivot re-latched after each roll. Screenshots at the floor and the logs live beside the spike artifacts in `build/`, gitignored — the numbers are what this document keeps.

## Felt reflection — one dial, two mirrors

M12 adds `FeltAppearance.reflectivity` (0…1, default 0, lenient-decoded like every channel since M8): 0 is today's matte cloth, 1 a cloth with fully opaque mirror images of the dice on it. The presets stay at 0; the dial is a "Reflection" slider in the editor's Table section. As with pace × viscosity, the *model* is one number and each engine lands it on different hardware:

| | SceneKit | RealityKit |
|---|---|---|
| mechanism | `SCNFloor.reflectivity` — the engine renders the scene mirrored and composites it *over* the cloth | unlit mirrored copies of the dice drawn *over* the opaque felt at alpha = dial, through a post-pass `ModelSortGroup` |
| at 0 | thin `SCNBox` (no pass exists) | the same opaque PBR felt, copies disabled |
| above 0 | `SCNFloor`, reflectivity = dial, no falloff | copies enabled, `blending = .transparent(opacity: dial)`; the felt is untouched |
| at 1 | cloth with opaque reflected dice | cloth with opaque copies |

Measured, not assumed: SceneKit's composite keeps the cloth — the felt away from the dice read the same at 0.3 and 0.8, and a dusk backdrop changed it by a few RGB points at most, so neither engine's mirror shows the environment; both show the dice.

- **SceneKit: the dial picks the geometry.** TD-4 had the felt become a box because `SCNFloor` logged `Pass FloorPass is not linked to the rendering graph` every frame at `reflectivity = 0`. Re-measured on the iOS 27 simulator: 152 lines in 10 s at 0, *none* at 0.5 — the pass is only unlinked while nothing consumes it. So the box stays the dial's zero (no pass, no spam, no offscreen render for a matte felt) and the floor is its positive range. The felt node is now a physics anchor with no geometry; a child `feltSurface` carries the box or the floor, and `applyFelt` swaps them at the boundary, keeping the one shared `SCNMaterial`. Rejected: an `SCNFloor` always, with a tiny minimum reflectivity to keep the pass linked — an offscreen scene render on every frame for nothing, on every default user's table.
- **`SCNFloor` UVs repeat every 100 world units.** The floor is an 11×11 unit quad (UV 0…1 across it) that the shader stretches, so its mesh sources say nothing about tiling; measured offscreen instead — `SCNRenderer`, orthographic camera spanning 120 units, a 10-square checker: 12 squares across at `contentsTransform` identity, 20 at a 100/60 scale. One texture unit per 100 world units, in both ortho and perspective. The box's face UVs run 0…1 across its 500 units, so its `feltSpan / span` scale and the floor's `100 / span` are the same density — a photo felt tiles identically on either geometry, which is what "keep the UVs the box gave photo felt" turned out to mean. (The first guess, "world units", put one photo across 6,000 units — the capture caught it as a felt with no visible tiling at all.) The floor's UVs also run 180° to the box's top face, so its scale is negative on both axes; what remains across the zero crossing is a phase offset — the box anchors its tiles at a face corner, the floor at the world origin — a one-time shift of the pattern when the dial leaves zero, accepted.
- **Falloff stays off.** `reflectionFalloffStart/End` would fade reflections with height above the floor; RealityKit's mirror has no such depth, and one dial must read the same on both engines.
- **RealityKit: copies, not sheen.** iOS RealityKit has no planar reflection pass, so the choice was between an IBL-only sheen (felt roughness from the dial — reflects the backdrop probe) and mirrored dice drawn into the felt. Copies won: a sheen never reflects the dice; from our mostly top-down camera a dielectric reflects ~4% at normal incidence, so it would read as nothing; and with no backdrop image there is no probe at all — the dial would do nothing on the default theme. The copies are the oldest trick in real-time graphics and show exactly what a floor mirror shows: the dice.
- **The mirror is an improper transform.** `MirrorPose` (`Model/`, unit-tested) gives the copy a `(1, −1, 1)` local scale, the die's rotation conjugated by that mirror (x and z imaginary parts flipped), and the position reflected across the felt's drawn top (`floorY − feltDrop` — TD-20 moved the mirror plane off the physics contact plane); `R′·(M v) = M·(R v)` for every vertex. Negative scale flips winding, and RealityKit does *not* compensate: with default culling the copy renders inside-out — solid looking, but its upward face shows the die's *top* value instead of the opposite face (measured: 2/2 and 4/4 without `faceCulling = .front`, 1/6 with it). Copies are synced from the dice every frame in `update` — derived, never simulated.
- **Copies are unlit.** A lit copy sits in its die's shadow and renders black. `UnlitMaterial` with the dice's face textures and a 0.75 tint stands in for "a reflection is dimmer than its object" — the tint dims the source material's own tint, so a face whose texture failed (its material tints the face color instead) still mirrors in color. Emission has no channel to ride on an unlit material, so a glowing die gets baked composites instead (TD-13): `DieFaceTexture.mirrorImages` draws each face's diffuse and emission images into one `.plusLighter` image — emission at alpha `min(intensity, 1)`, so a peak above 1 glows at full strength in the mirror rather than proportionally, the approximation the unlit path accepts; the emission image's alpha is a glow mask (opaque only where its packed color is non-black), so the bake raises opacity exactly where light lands and a glass die's body keeps its `1 − t` in the reflection regardless of glow intensity. The copies still ignore the backdrop probe's tint — TD-13's remaining half.
- **Draw order beats depth: the copies paint over the felt.** A copy sits *under* the felt, where depth testing hides it. The first cut made the felt see-through (`opacity = 1 − dial`), and went through two failures: with the dome showing through, the table went 80% black at 0.8 where SceneKit's stayed green; with an opaque lit twin of the felt under the copies, the twin received the dice's shadow 23 cm below the surface — through the cloth that read as a shadow floating under a solid mirror (RealityKit has no per-entity *receive* flag; `DynamicLightShadowComponent` is cast-only). The mechanism that works keeps the felt opaque and untouched: felt and copies share a `ModelSortGroup(depthPass: .postPass)`, which draws its members' color in `order` and their depth afterwards — so the copies, ordered after the felt, paint on top of it at `opacity = dial`, and `copy × dial + felt × (1 − dial)` is exactly SceneKit's composite. The dice stay out of the group, so normal depth testing still lets a die hide the copy under it (measured top-down: no ghost over the die). One surface, one shadow, nothing floating. Copies cast no shadows — under the felt there is nothing for one to land on.
- **A straight-down camera sees no reflection.** The mirror image of a resting die lies directly under it; both the home pose and the fit look straight down, so the dial reads only once the user orbits — which is what free orbiting is for. The `-orbit <deg>` dev flag parks the camera at an elevation every time the fit latches, because `simctl` has no finger: it is the reflection's measuring stick the way `-cameraLog` is the floor's.
- **The drawn felt sits a hair under the physics plane (TD-20).** A settled die's bottom face and the felt's top face were coplanar, so the contact edge z-fought — and M13's translucent body lets the shimmer read through the glass. Neither register option shipped: resting the die a fraction above the felt would move the physics contact (rest feel, settle detection), and neither engine sells a cheap depth bias (RealityKit's `ModelSortGroup.DepthPass` is pre/post only; `SCNMaterial` has no polygon offset). What both engines already had was the visual/collision split — SceneKit's `felt` anchor vs `feltSurface` child, RealityKit's mesh vs shape resources — so only the *drawn* top drops `Bounds.feltDrop` (~0.5 mm — deep enough to split the resting depth values and absorb brief impact penetration, too small to see) below `floorY` while the collider keeps the contact plane. RealityKit's felt became the same anchor+`feltSurface`-child shape to make that possible, and the mirror plane moved to the drawn surface so a copy's top face lands `feltDrop` under the cloth — a reflection's proper place — instead of z-fighting its die's resting bottom.

## Glass dice — one dial, alpha in the face texture

M13 adds `DieAppearance.translucency` (0…1, default 0, lenient-decoded like every channel since M8): 0 is today's opaque resin, 1 a fully clear body. The presets stay at 0; the dial is a "Translucency" slider in the editor's Die section, and `-translucency <0…1>` shadows it for capture runs through `DieAppearance.effective` — the `-pace` pattern, never written back.

The load-bearing decision is that **the face image's alpha is the translucency map**: body α = the color's own alpha × `1 − t`, ink keeps the pip color's alpha (the dial never touches it) — so the same `UIImage` serves as SceneKit's `transparent.contents` and (unchanged) the diffuse RGB on both engines. RealityKit's opacity slot needs the same split as a grayscale map (`DieFaceTexture.opacityImages`, below). Ink stays at full strength at every setting: glass you can still read. `Ink` keys on the clamped translucency so slider ticks can't mint duplicate art, and emission images keep a glow mask in alpha — opaque only where the packed color is non-black — so the composite adds opacity exactly where light is added; the engines' own emission channels read RGB only, so the mask costs them nothing.

M14 closed the second glass channel TD-15 exposed: a die color picked with opacity below 1 at dial 0 rendered opaque on RealityKit but single-sided-blended on SceneKit — two engines, two answers. The resolution makes the dial the *only* glass channel by pinning die colors to alpha 1 at both ingresses: `DieAppearance.init(from:)` rewrites stored alphas on decode (healing already-persisted picker opacities on the next decode→persist), and the editor's Face/Pips pickers pass `supportsOpacity: false` behind an alpha-pinning binding so the opacity slider can't lie about a channel that doesn't exist. The pin is `DieAppearance`-scoped — `CodableColor` is shared with felt and emission colors, which keep their alpha — and the memberwise init stays unpinned for tests and presets. Felt opacity was judged meaningless and deliberately left unpinned: the picker still offers it, so a translucent felt can diverge across engines — accepted. With color α = 1 the split reduces to body α = `1 − t`, ink α = 1: one dial, one answer, on both engines.

| | SceneKit | RealityKit |
|---|---|---|
| mechanism | `transparent.contents` = the face image; `isDoubleSided`; `transparencyMode = .dualLayer` | `blending = .transparent(opacity: grayscale alpha map)`; `faceCulling = .none` |
| back faces | double-sided material — far-side ink reads through | both windings draw |
| at 0 | untouched — the translucent branch doesn't exist | untouched |

Measured on the iOS 27 simulator (neutral-bright pixel counts over the dice region, ivory theme):

| translucency | SceneKit | RealityKit |
|---|---|---|
| 0 | 13 537 | 4 323 |
| 0.6 | 0 | 5 |
| 1.0 | 365 | 5 |

**RealityKit's opacity sampler reads a color channel, not alpha.** The first cut bound the face image itself as the opacity texture and the counts above passed it — a bright-pixel count can't tell "body went clear" from "body went wrong". A close capture could: the white body rendered near-opaque and the black ink clear, glow gone with it — opacity was following the image's RGB. `DieFaceTexture.opacityImages` now draws the same alpha split as an opaque grayscale image (`.raw` semantic) for that slot; re-captured at 0 / 0.6 / 1.0 with glowing pips: translucent body, solid glowing ink, far-side pips reading through, and at 1.0 only ink and the specular edge remain. The unlit mirror copies do honor their color texture's alpha (at 1.0 the reflection is pips only). At 1.0 both engines leave only the ink: pip/numeral marks stay readable on the bare felt. `.dualLayer` vs `.aOne` was A/B'd: `.aOne` left ~1 000 dim-neutral pixels at 0.6 where `.dualLayer` left none — dual-layer sorts front and back faces independently, which is what a double-sided translucent solid wants; both are deprecated alongside SceneKit itself (TD-1), and `.dualLayer` stayed.

- **Emission survives translucency on both engines** — the emission channel is independent of the blend path; captures with glowing pips over a 0.6 dial show the glow on the dice *and* in the felt reflection on both engines (the RealityKit mirror's glow is the TD-13 composite bake; SceneKit's `SCNFloor` reflects the scene natively).
- **Refraction is deferred, not shipped.** SceneKit shader modifiers expose surface parameters but no scene-color/framebuffer input — true refraction wants an `SCNTechnique` render-to-texture pass. RealityKit `CustomMaterial` surface shaders modify material attributes the same way; there is no framebuffer read either, so its ceiling is environment-only. Recorded as TD-14.
- **`fresnelExponent` was left out.** It is documented for the reflective/basic shading models; under `.physicallyBased` there is no measured use for it here, and the alpha map already gives the glass edge its read.
- **Known limits.** A translucent die still casts a solid shadow — `castsShadow`/the shadow component are per-node, and per-pixel shadow alpha would need a custom shadow pass; accepted. Transparent sorting between overlapping dice is engine-managed — captures at the default count show no artifacts, a six-dice glass pile is untested. The RealityKit mirror composite inherits the face alpha (translucency joined `MirrorInk`'s key), so a glass die's reflection dims further — consistent, corner-case, accepted.
