import CoreMedia
import os
import RealityKit
import UIKit

/// World construction for the RealityKit table, mirroring
/// `DiceTableController+Scene.swift`. Two structural differences worth
/// noticing:
///
/// * The play volume is the SceneKit one **÷100** — RealityKit speaks meters
///   (a die is ~3 cm), and there is no `physicsWorld.speed` to tune, so the
///   roll plays at real-time gravity. Tuning numbers never port; structure
///   does.
/// * Invisible bounds need no `isHidden`: an entity without a
///   `ModelComponent` simply renders nothing. Physics is a component, not
///   a node type — the collision-only walls are entities with physics but
///   no model.
extension RealityTableController {

    func setUpScene() {
        setUpCamera()
        setUpLighting()
        setUpTable()
        setUpSimulation()
        spawnDice(dieCount)
        applyDynamics()
        setUpPreview()
        // Dice and felt already read the stored appearance at build —
        // the lighting rig is the one piece that waits for this pass.
        applyLighting(theme.appearance.lighting, in: root)
        applyLighting(theme.appearance.lighting, in: previewRoot)
        applyBackdrop(theme.appearance.backdrop)
    }

    /// The camera's rest pose (meters). `axis` — the direction fitting
    /// slides along — is the normalized home offset, so the view axis
    /// always passes exactly through the cluster centroid without ever
    /// re-aiming (orientation stays fixed; no `look(at:)` gimbal edge).
    private enum CameraHome {
        static let position = SIMD3<Float>(0, 0.42, 0.03)
        static let fieldOfView: Float = 55
        static var axis: SIMD3<Float> { simd_normalize(position) }
        static var distance: Float { simd_length(position) }
    }

    /// Scripted-fit tuning (M9b) — the SceneKit `Fit` in meters.
    /// `speed` gates: above it dice are flying and the camera holds home;
    /// the settle threshold is 0.02 m/s, so 0.10 is "final tumbling."
    private enum Fit {
        static let speed: Float = 0.10
        /// Re-flight bar — twice `speed`, the SceneKit `Fit`'s rule in
        /// meters: the armed fit's frozen target goes stale if dice
        /// genuinely re-accelerate, so the gate releases and the camera
        /// goes home until they slow again. The band keeps threshold
        /// hover from flapping the target.
        static let reflight: Float = speed * 2
        /// Dwell below `speed` before the fit arms — seconds of capped
        /// frame dt, the SceneKit `Fit`'s rule: arming the instant the
        /// dice dip under `speed` read as the camera catching them
        /// mid-roll.
        static let armDelay: Float = 0.5
        /// Per-axis breathing room: a die's silhouette half-diagonal
        /// (~2.6 cm) plus ~1.5 cm of visible felt — the extreme die sits
        /// inside the frame, not flush against it.
        static let padding: Float = 0.04
        /// Floor and far cap: the floor keeps a compact cluster or a lone
        /// die from filling the screen; the cap isn't a constant — it's
        /// "the widest cluster the volume can hold," computed per-frame.
        /// Each axis's worst case is a die center pinned at that wall —
        /// half-extent + padding.
        static let minDistance: Float = 0.22
        static var volumeExtents: SIMD2<Float> {
            .init(Bounds.halfX + padding, Bounds.halfZ + padding)
        }
        static let rate: Float = 5
        /// Converged-pose epsilon — ~2 mm at meter scale.
        static let epsilon: Float = 0.002
        /// A paused renderer resumes with the whole pause inside `dt`
        /// (damp ≈ 1 → snap). Capping at 100 ms keeps resumes gliding.
        static let maxDt: Float = 0.1
    }

    /// Per-frame camera framing, called from `update`. Target flips
    /// home↔fitted on the speed gate; the damped glide between them is the
    /// "one animation eases into another" the feature calls for. Once the
    /// fitted pose converges after a settle, `fitConverged` latches and the
    /// fit stops writing — between-rolls orbit gestures are then free,
    /// with no per-frame tug-of-war. `roll()` clears the latch.
    func updateCameraFit(dt rawDt: Float) {
        guard cameraFitEnabled, !fitConverged,
              let camera = cameraEntity else { return }
        let dt = min(rawDt, Fit.maxDt)
        let positions = dice.map { $0.position }
        let fastest = dice.compactMap { die -> Float? in
            guard let motion = die.components[PhysicsMotionComponent.self] else { return nil }
            return simd_length(motion.linearVelocity)
        }.max() ?? 0
        let box = CameraFit.boundingBox(of: positions, padding: Fit.padding)
        let maxDistance = CameraFit.requiredDistance(
            xExtent: Fit.volumeExtents.x, zExtent: Fit.volumeExtents.y,
            verticalFieldOfView: CameraHome.fieldOfView,
            aspect: Float(viewAspect))
        // One-way gate per roll against threshold hover — but
        // `CameraFit.Gate` freezes the box at the arm edge so the damped
        // glide has a static destination: the live box kept moving under
        // creeping dice and `fitConverged` never landed (TD-19).
        // `reflight` still releases it on genuine re-acceleration. Once
        // `isRolling` clears the live box is the target again — resting
        // dice make it static, and it frames the true rest cluster.
        let liveFit = CameraFit.FitTarget(center: box.center, extents: box.extents)
        fitGate.update(isRolling: isRolling, fastest: fastest, dt: dt,
                       speed: Fit.speed, reflight: Fit.reflight,
                       armDelay: Fit.armDelay, liveBox: liveFit)
        let fitting = !positions.isEmpty && (!isRolling || fitGate.armed)
        let fitted = fitGate.target(isRolling: isRolling, liveBox: liveFit)
        // Distance derives from whichever box is selected — the frozen
        // extents with the *live* aspect, so a mid-roll rotation can't
        // strand a stale zoom.
        var distance = CameraFit.requiredDistance(
            xExtent: fitted.extents.x, zExtent: fitted.extents.y,
            verticalFieldOfView: CameraHome.fieldOfView,
            aspect: Float(viewAspect))
        distance = min(max(distance, Fit.minDistance), maxDistance)
        let target = fitting
            ? fitted.center + CameraHome.axis * distance
            : CameraHome.position
        // NaN transforms never recover — snap instead of damping poison.
        if !camera.position.x.isFinite {
            camera.position = CameraHome.position
        }
        // Settled + arrived: snap the last millimeters and hand the camera
        // back to the user. Only when not rolling — dice may still drift
        // while the settle gate runs.
        if !isRolling, fitting,
           simd_distance(camera.position, target) < Fit.epsilon,
           abs(simd_dot(camera.orientation, cameraHomeOrientation)) > 0.9999 {
            camera.position = target
            camera.orientation = cameraHomeOrientation
            orbitPivot = fitted.center
            fitConverged = true
            if let degrees = DevFlags.orbitElevation {
                park(camera, atElevationDegrees: Float(degrees))
            }
            return
        }
        camera.position = CameraFit.damp(
            camera.position, toward: target, rate: Fit.rate, dt: dt)
        // Orientation isn't the fit's knob — but a between-rolls orbit
        // should ease back to the rest pose, not linger. `CameraFit.damp`
        // guards the identical-quat NaN `simd_slerp` hits.
        camera.orientation = CameraFit.damp(
            camera.orientation, toward: cameraHomeOrientation,
            rate: Fit.rate, dt: dt)
    }

    /// Custom-orbit tuning (M11) — the stock `.orbit` control's feel,
    /// measured on it before it was replaced: 0.22° of rotation per point
    /// of finger travel, both axes alike. Dolly stays outside the dice and
    /// inside the backdrop dome (4 m); the fit's own range is 0.22–~1 m.
    private enum Orbit {
        static let degreesPerPoint: Float = 0.2
        static let radiusRange: ClosedRange<Float> = 0.08...2.0
    }

    /// One-finger drag, in points since the last event. Ignored while the
    /// fit owns the camera (`cameraFitEnabled && !fitConverged`) — the
    /// suppression TD-10 called impossible while the orbit belonged to
    /// RealityKit. Both deltas read negative: measured on the stock
    /// control, right and down are minus in this convention — the camera
    /// chases the finger's opposite, so the scene follows the finger.
    func orbit(by delta: CGSize) {
        guard let camera = orbitableCamera else { return }
        let perPoint = Orbit.degreesPerPoint * .pi / 180
        let pose = CameraOrbit.orbit(
            CameraOrbit.pose(of: camera.position, about: orbitPivot),
            azimuthDelta: -Float(delta.width) * perPoint,
            elevationDelta: -Float(delta.height) * perPoint,
            radiusScale: 1, radiusRange: Orbit.radiusRange)
        if DevFlags.cameraLog {
            print(String(format: "[DiceLab] orbit d=(%.1f,%.1f) -> az=%.1f° elev=%.1f° r=%.3f",
                         delta.width, delta.height,
                         pose.azimuth * 180 / .pi, pose.elevation * 180 / .pi, pose.radius))
        }
        place(camera, at: pose)
    }

    /// Pinch, as the ratio of this event's magnification to the last
    /// one's — magnification above 1 (pinch out) zooms in.
    func dolly(by scale: CGFloat) {
        guard let camera = orbitableCamera, scale.isFinite, scale > 0
        else { return }
        let pose = CameraOrbit.orbit(
            CameraOrbit.pose(of: camera.position, about: orbitPivot),
            azimuthDelta: 0, elevationDelta: 0,
            radiusScale: 1 / Float(scale), radiusRange: Orbit.radiusRange)
        if DevFlags.cameraLog {
            print(String(format: "[DiceLab] dolly x%.3f -> r=%.3f", scale, pose.radius))
        }
        place(camera, at: pose)
    }

    /// The camera, if the user may move it right now: control on, and the
    /// fit either off or latched.
    private var orbitableCamera: Entity? {
        guard cameraControlEnabled, fitConverged || !cameraFitEnabled
        else { return nil }
        return cameraEntity
    }

    private func place(_ camera: Entity, at pose: CameraOrbit.Pose) {
        let position = CameraOrbit.position(of: pose, about: orbitPivot)
        // A NaN transform blanks the frame for good (see the fit) — never
        // write one.
        guard position.x.isFinite, position.y.isFinite,
              position.z.isFinite else { return }
        camera.look(at: orbitPivot, from: position, relativeTo: nil)
    }

    /// `-orbit` park: re-aim the converged camera at `degrees` elevation
    /// about the current pivot — same math the drag gesture runs through.
    private func park(_ camera: Entity, atElevationDegrees degrees: Float) {
        let pose = CameraOrbit.pose(of: camera.position, about: orbitPivot)
        place(camera, at: CameraOrbit.orbit(
            pose, azimuthDelta: 0, elevationDelta: degrees * .pi / 180 - pose.elevation,
            radiusScale: 1, radiusRange: Orbit.radiusRange))
    }

    private func setUpCamera() {
        let camera = Entity()
        camera.components.set(PerspectiveCameraComponent(
            near: 0.01, far: 10, fieldOfViewInDegrees: CameraHome.fieldOfView))
        // ~45 cm above the felt, pulled slightly toward the viewer for the
        // same gentle tilt the SceneKit camera uses.
        camera.look(at: .zero, from: CameraHome.position, relativeTo: nil)
        root.addChild(camera)
        cameraEntity = camera
        cameraHomeOrientation = camera.orientation
    }

    /// `-boundsProbe` diagnostics: flags the first position a die is seen
    /// outside the play volume (naming the face it crossed) and dumps rest
    /// positions at settle.
    private static let probeLog = Logger(subsystem: "DiceLab", category: "bounds")

    func probeBounds() {
        guard DevFlags.boundsProbe else { return }
        for (i, die) in dice.enumerated() {
            let p = die.position
            let out: String
            if p.y > Bounds.ceilingY { out = "ceiling" }
            else if p.y < Bounds.floorY { out = "floor" }
            else if abs(p.x) > Bounds.halfX { out = "x-wall" }
            else if abs(p.z) > Bounds.halfZ { out = "z-wall" }
            else { continue }
            if probeEscaped.insert("\(i)-\(out)").inserted {
                let m = "escape via \(out): die \(i) at \(p.x),\(p.y),\(p.z)"
                Self.probeLog.error("\(m)")
                print("[DiceLab] \(m)")
            }
        }
    }

    func probeRest() {
        guard DevFlags.boundsProbe else { return }
        for (i, die) in dice.enumerated() {
            let p = die.position
            Self.probeLog.notice("rest: die \(i) at \(p.x),\(p.y),\(p.z)")
            print("[DiceLab] rest: die \(i) at \(p.x),\(p.y),\(p.z)")
        }
    }

    /// Entities the appearance pass reaches for by name — the alternative
    /// is stored refs on the main class, and a name is honest enough for
    /// five fixed entities.
    private enum EntityName {
        static let felt = "felt"
        static let feltSurface = "feltSurface"
        static let keyLight = "keyLight"
        static let fillLight = "fillLight"
        static let backdropDome = "backdropDome"
        static let iblProbe = "iblProbe"
    }

    private func setUpLighting() {
        // Key light: the `DirectionalLight` entity type — the bare component
        // exposes no shadow on iOS, the entity does.
        let light = DirectionalLight()
        light.name = EntityName.keyLight
        light.light.intensity = 2500
        light.shadow = DirectionalLightComponent.Shadow(
            maximumDistance: 1.0, depthBias: 4.0)
        light.look(at: .zero, from: [0.2, 1.0, 0.15], relativeTo: nil)
        root.addChild(light)

        // Fill: a dim point light above the table so shadow sides aren't
        // pitch black — iOS RealityKit has no ambient-light component.
        let fill = PointLight()
        fill.name = EntityName.fillLight
        fill.light.intensity = 500
        fill.light.attenuationRadius = 2
        fill.position = [0, 0.5, 0.3]
        root.addChild(fill)
    }

    /// The play volume in meters — SceneKit's `Bounds` ÷100.
    private enum Bounds {
        static let halfX: Float = 0.10     // x ∈ −0.10…0.10
        static let halfZ: Float = 0.15     // z ∈ −0.15…0.15
        static let floorY: Float = -0.08
        static let ceilingY: Float = 0.12
        /// Collider thickness — a *tunneling* margin, not a visual one.
        /// RealityKit's discrete check runs once per rendered frame: a die
        /// tossed at ~6 m/s travels ~0.10 m at 60 Hz (0.20 at a 30 fps dip),
        /// so a 0.04 slab is inside one step's reach whenever CCD misses.
        /// The inner face stays put regardless — each bound's position is
        /// `inner + thickness/2` — so the margin is free. 0.24 keeps a
        /// ~7 m/s solver spike inside at 30 fps.
        static let thickness: Float = 0.24
        static let span: Float = 0.60
        /// The felt's *visible* reach: past the backdrop dome's radius, so
        /// every sightline to its rim exits the dome first and the edge
        /// hides behind the dome wall — RealityKit's stand-in for the
        /// SceneKit fog dissolve. Collision stays `span`-sized.
        static let feltSpan: Float = 20
        /// How far the *drawn* felt top sits under the physics contact
        /// plane — the SceneKit `feltDrop` in meters: a resting die's
        /// bottom face and a coplanar felt top z-fight, and M13's
        /// translucent body lets the shimmer read through the glass
        /// (TD-20). Only the `feltSurface` child's mesh drops; the
        /// collider keeps `floorY`. 0.5 mm on a 30 mm die — deep enough
        /// to absorb brief impact penetration, too small to see at rest.
        static let feltDrop: Float = 0.0005
        static let dieEdge: Float = 0.03
        static let dieMass: Float = 0.02   // kg — impulse tuning assumes it
        /// The d20's circumradius: face-to-face ≈ 0.032 m against the
        /// cube's 0.03 edge — the same relative sizing as SceneKit's
        /// 2-unit radius against the 3-unit box.
        static let d20Radius: Float = 0.02
    }

    /// Friction/restitution pairs — named because they're the dials a device
    /// tuning pass would reach for first (TD-6). Restitution sits higher than
    /// SceneKit's implicit defaults: real-time gravity gives each bounce less
    /// airtime than `speed = 3` physics, so the energy has to come back at
    /// contact rather than hang in the air.
    enum PhysicsTune {
        static let tableFriction: Float = 0.6
        static let tableRestitution: Float = 0.45
        static let dieFriction: Float = 0.4
        static let dieRestitution: Float = 0.6
        /// Below SceneKit's implicit 0.1s — heavy damping reads as
        /// mid-air molasses at meter scale; felt friction does the stopping.
        /// Also the `viscosity = 0` baseline for `applyDynamics`.
        static let linearDamping: Float = 0.05
        static let angularDamping: Float = 0.05
        /// Per-unit drag gain: viscosity 1 → damping 0.4, the dial's 2 →
        /// 0.75 — mid-air molasses at the top end.
        static let viscosityGain: Float = 0.35
    }

    /// Throw-feel tuning: a `PhysicsSimulationComponent` on `root` makes it
    /// the simulation entity for everything below (community guidance is to
    /// host it on the *parent* of physics bodies, not on a body itself —
    /// odd behavior otherwise). `clock` is the dial the SceneKit table gets
    /// from `physicsWorld.speed`: a `CMTimebase` sourced on the host clock,
    /// whose `rate` scales simulated seconds per wall second. Verified on
    /// simulator via `-impulseLog`: settle wall-time tracks ~1/rate —
    /// monotonic but sub-linear, so the solver likely clamps per-frame dt.
    /// `gravity` and `solverIterations` ride defaults.
    private func setUpSimulation() {
        var timebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(
                allocator: nil,
                sourceClock: CMClockGetHostTimeClock(),
                timebaseOut: &timebase) == noErr,
              let timebase
        else { return }
        simulationTimebase = timebase
        var simulation = PhysicsSimulationComponent()
        simulation.clock = timebase
        root.components.set(simulation)
    }

    /// Re-tunes the live world in place. `CMTimebaseSetRate` rewrites the
    /// clock in place — no component swap — and damping is a property on
    /// each die's `PhysicsBodyComponent`; both are mid-roll safe. Pace and
    /// viscosity stay orthogonal the same way the SceneKit side does:
    /// damping is sim-space, so `pace` changes playback, `viscosity`
    /// changes the trajectory.
    func applyDynamics() {
        let pace = DevFlags.paceOverride ?? dynamics.pace
        if let timebase = simulationTimebase {
            CMTimebaseSetRate(timebase, rate: Float64(pace))
            if DevFlags.impulseLog {
                print("[DiceLab] rk pace=\(pace) rate=\(CMTimebaseGetRate(timebase))")
            }
        }
        let damping = PhysicsTune.linearDamping
            + PhysicsTune.viscosityGain * Float(dynamics.viscosity)
        for die in dice {
            guard var body = die.components[PhysicsBodyComponent.self] else { continue }
            body.linearDamping = damping
            body.angularDamping = damping
            die.components.set(body)
        }
    }

    /// Physics material shared by table and dice — the SceneKit scene's
    /// implicit defaults made explicit: grippy felt, lively dice.
    private static let tableMaterial = PhysicsMaterialResource.generate(
        friction: PhysicsTune.tableFriction, restitution: PhysicsTune.tableRestitution)
    private static let dieMaterial = PhysicsMaterialResource.generate(
        friction: PhysicsTune.dieFriction, restitution: PhysicsTune.dieRestitution)

    private func setUpTable() {
        // Visible felt: a thin box whose drawn top face sits `feltDrop`
        // under floorY (the collider's top stays on it — TD-20). SCNFloor's
        // infinite plane has no direct RK analog; a box is honest geometry.
        // The mesh overshoots the dome's radius so the rim is always hidden
        // behind it; the collision shape stays table-sized.
        //
        // Physics anchor and drawn surface are separate entities — the
        // SceneKit `felt`/`feltSurface` split — so the visual top can sit
        // `feltDrop` under the contact plane: a resting die's bottom face
        // and a coplanar felt top z-fight, and M13's translucent body
        // lets the shimmer read through the glass (TD-20). The collider
        // keeps `floorY`; only the child's mesh drops.
        let felt = Entity()
        felt.name = EntityName.felt
        let feltShape = ShapeResource.generateBox(
            size: [Bounds.span, Bounds.thickness, Bounds.span])
        felt.components.set(CollisionComponent(shapes: [feltShape]))
        felt.components.set(PhysicsBodyComponent(
            shapes: [feltShape], density: 1,
            material: Self.tableMaterial, mode: .static))
        felt.position = [0, Bounds.floorY - Bounds.thickness / 2, 0]
        let feltSurface = Entity()
        feltSurface.name = EntityName.feltSurface
        feltSurface.components.set(ModelComponent(
            mesh: .generateBox(size: [Bounds.feltSpan, Bounds.thickness, Bounds.feltSpan]),
            materials: [Self.feltMaterial(for: theme.appearance.felt)]))
        feltSurface.components.set(ModelSortGroupComponent(
            group: Self.mirrorSortGroup, order: Mirror.feltOrder))
        feltSurface.position.y = -Bounds.feltDrop
        felt.addChild(feltSurface)
        root.addChild(felt)

        // Walls + ceiling: collision-only entities — no ModelComponent, so
        // nothing renders. That's the ECS version of `isHidden`: physics is
        // a component, visuals are a component, and a wall needs only one.
        // (The M9b translucent panels are gone — fully invisible is the ask.)
        let wallY = (Bounds.floorY + Bounds.ceilingY) / 2
        func bound(_ size: SIMD3<Float>, at position: SIMD3<Float>) {
            let shape = ShapeResource.generateBox(size: size)
            let wall = Entity()
            wall.components.set(CollisionComponent(shapes: [shape]))
            wall.components.set(PhysicsBodyComponent(
                shapes: [shape], density: 1,
                material: Self.tableMaterial, mode: .static))
            wall.position = position
            root.addChild(wall)
        }

        bound([Bounds.span, Bounds.thickness, Bounds.span],
              at: [0, Bounds.ceilingY + Bounds.thickness / 2, 0])          // ceiling
        bound([Bounds.thickness, Bounds.span, Bounds.span],
              at: [Bounds.halfX + Bounds.thickness / 2, wallY, 0])         // +x
        bound([Bounds.thickness, Bounds.span, Bounds.span],
              at: [-Bounds.halfX - Bounds.thickness / 2, wallY, 0])        // −x
        bound([Bounds.span, Bounds.span, Bounds.thickness],
              at: [0, wallY, Bounds.halfZ + Bounds.thickness / 2])         // +z
        bound([Bounds.span, Bounds.span, Bounds.thickness],
              at: [0, wallY, -Bounds.halfZ - Bounds.thickness / 2])        // −z

        // The visible backdrop is geometry, not a scene property — iOS
        // RealityKit has no `scene.background` (that's SceneKit's
        // convenience). An inside-out unlit sphere plays skybox: front-face
        // culling leaves the inward surfaces, no winding-flip scale needed.
        // It stays enabled even with no backdrop — a disabled dome leaves
        // the `RealityView` transparent where the felt doesn't reach, and
        // the window behind it renders as a blank white screen.
        // Radius keeps the camera (max retreat < 1 m) and its far plane
        // (10 m) comfortably inside.
        let dome = ModelEntity(
            mesh: .generateSphere(radius: Backdrop.domeRadius),
            materials: [Self.domeMaterial()])
        dome.name = EntityName.backdropDome
        root.addChild(dome)

        // The IBL probe's host — an inert entity `applyBackdrop` sets and
        // removes `VirtualEnvironmentProbeComponent` on. A component, not a
        // light: physics is a component, lighting influence is too.
        let probe = Entity()
        probe.name = EntityName.iblProbe
        root.addChild(probe)
    }

    /// Backdrop staging constants — the dome is big enough to read as
    /// "the room," small enough to stay inside the 10 m far plane.
    private enum Backdrop {
        static let domeRadius: Float = 4
    }

    /// The dome's idle material — opaque black, inside-out. Any backdrop
    /// image swaps it for the textured variant; `.none` lands here so the
    /// view is never transparent.
    private static func domeMaterial() -> UnlitMaterial {
        var material = UnlitMaterial(color: .black)
        material.faceCulling = .front
        return material
    }

    /// Spawn geometry in meters — same spread rule as SceneKit, scaled ÷100.
    private enum Spawn {
        static let span: Float = 0.16
        static let maxSpacing: Float = 0.045
        /// The meter-scale d20 stagger: the 0.032 spacing at six dice is
        /// under a radius-0.02 d20's ~0.034 x footprint, and the row
        /// can't widen — so dice zig-zag ±0.02 in z, landing ≈0.051
        /// apart, past the 0.04 diameter in any orientation.
        static let d20Stagger: Float = 0.02
    }

    /// Spawn slots centered on the table midline; a lone die or a cube
    /// row stays on z = 0. Static and pure so tests can pin the geometry
    /// — the mirror of the SceneKit version.
    static func spawnPositions(count: Int, shape: DieShape) -> [SIMD3<Float>] {
        guard count > 0 else { return [] }
        let spacing = min(Spawn.maxSpacing, Spawn.span / Float(max(count - 1, 1)))
        let first = -spacing * Float(count - 1) / 2
        return (0..<count).map {
            let stagger = shape == .d20 && count > 1
                ? ($0.isMultiple(of: 2) ? Spawn.d20Stagger : -Spawn.d20Stagger)
                : 0
            return SIMD3(first + spacing * Float($0), 0, stagger)
        }
    }

    func spawnDice(_ count: Int) {
        let dieAppearance = theme.appearance.die.effective
        let faceMaterials = Self.materials(shape: dieShape,
                                           appearance: dieAppearance)
        let mirrorMaterials = Self.mirrorMaterials(
            of: faceMaterials, appearance: dieAppearance,
            shape: dieShape,
            reflectivity: theme.appearance.felt.reflectivity)
        for position in Self.spawnPositions(count: count, shape: dieShape) {
            let die = Self.makeDie(at: position, shape: dieShape,
                                   appearance: dieAppearance)
            dice.append(die)
            root.addChild(die)
            let mirror = ModelEntity(mesh: Self.dieMesh(for: dieShape),
                                     materials: mirrorMaterials)
            // Under the felt there is nothing a copy's shadow could land on
            // — the die already draws the one shadow a mirror shows — so
            // the shadow map needn't carry the copies at all.
            mirror.components.set(DynamicLightShadowComponent(castsShadow: false))
            mirror.components.set(ModelSortGroupComponent(
                group: Self.mirrorSortGroup, order: Mirror.copyOrder))
            // Posed at birth, not on the first update tick — an identity
            // transform would stand a third die on the origin for a frame.
            mirror.transform = Self.mirrorTransform(for: die)
            mirror.isEnabled = theme.appearance.felt.reflectivity > 0
            mirrors.append(mirror)
            root.addChild(mirror)
        }
    }

    /// Re-skins the whole table in place — dice, felt, and lighting preset.
    /// Materials are just a component property, so the swap is a straight
    /// reassignment; felt and lights are found by name.
    func applyAppearance() {
        let appearance = theme.appearance
        let dieAppearance = appearance.die.effective
        let materials = Self.materials(shape: dieShape, appearance: dieAppearance)
        for die in dice {
            die.components[ModelComponent.self]?.materials = materials
        }
        previewDie?.components[ModelComponent.self]?.materials = materials
        // The mirrors wear unlit twins of the same skins — and the dial
        // toggles whether they draw at all.
        let mirrorMaterials = Self.mirrorMaterials(
            of: materials, appearance: dieAppearance, shape: dieShape,
            reflectivity: appearance.felt.reflectivity)
        for mirror in mirrors {
            mirror.components[ModelComponent.self]?.materials = mirrorMaterials
            mirror.isEnabled = appearance.felt.reflectivity > 0
        }
        if let surface = root.findEntity(named: EntityName.feltSurface) {
            surface.components[ModelComponent.self]?.materials =
                [Self.feltMaterial(for: appearance.felt)]
        }
        applyLighting(appearance.lighting, in: root)
        applyLighting(appearance.lighting, in: previewRoot)
        applyBackdrop(appearance.backdrop)
    }

    /// The same image does backdrop double duty, the RealityKit way: the
    /// *visible* backdrop is the dome's unlit texture, and the *lighting*
    /// backdrop is a `VirtualEnvironmentProbeComponent` built async
    /// (equirect → cube `TextureResource` → `EnvironmentResource` → probe).
    /// SceneKit did both in two scene-property lines — here the visible
    /// part is geometry and the lighting part is a generated component.
    /// An LDR photo still works as a probe source; it just lights without
    /// the over-range dynamic range a real .hdr environment carries.
    private func applyBackdrop(_ backdrop: BackdropAppearance) {
        guard backdrop != appliedBackdrop else { return }
        appliedBackdrop = backdrop
        backdropGeneration += 1
        let generation = backdropGeneration
        // Dome and probe live in both worlds — the preview die must
        // answer to the same environment the table does.
        let domes = [root, previewRoot].compactMap {
            $0.findEntity(named: EntityName.backdropDome)
        }
        let probes = [root, previewRoot].compactMap {
            $0.findEntity(named: EntityName.iblProbe)
        }
        guard let image = BackdropImage.resolve(backdrop),
              let cgImage = image.cgImage else {
            // No backdrop → plain black dome, still enabled: disabling it
            // would leave the RealityView transparent where the felt
            // doesn't reach — a white screen in light mode.
            for dome in domes {
                dome.components[ModelComponent.self]?.materials =
                    [Self.domeMaterial()]
            }
            for probe in probes {
                probe.components.remove(VirtualEnvironmentProbeComponent.self)
            }
            return
        }
        if let texture = try? TextureResource(
            image: cgImage, options: .init(semantic: .color)) {
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.faceCulling = .front
            for dome in domes {
                dome.components[ModelComponent.self]?.materials = [material]
            }
        }
        Task {
            var environment: EnvironmentResource?
            if let cube = try? await TextureResource(
                cubeFromEquirectangular: cgImage,
                options: .init(semantic: .color)) {
                environment = try? await EnvironmentResource(
                    cube: cube, options: .init())
            }
            guard generation == backdropGeneration else { return }
            for probe in probes {
                if let environment {
                    probe.components.set(VirtualEnvironmentProbeComponent(
                        source: .single(.init(environment: environment))))
                } else {
                    // Conversion failed — stale environment light is worse
                    // than none; the analytic rig carries the scene.
                    probe.components.remove(
                        VirtualEnvironmentProbeComponent.self)
                }
            }
        }
    }

    /// One mood per preset — RealityKit's mapping is key/fill intensity.
    /// Applies under any named-light parent, so the preview honors the picker.
    private func applyLighting(_ preset: LightingPreset, in parent: Entity) {
        let key = parent.findEntity(named: EntityName.keyLight) as? DirectionalLight
        let fill = parent.findEntity(named: EntityName.fillLight) as? PointLight
        switch preset {
        case .studio:   key?.light.intensity = 2500; fill?.light.intensity = 500
        case .soft:     key?.light.intensity = 1800; fill?.light.intensity = 800
        case .dramatic: key?.light.intensity = 3400; fill?.light.intensity = 200
        }
    }

    /// Color felt or the user's photo — `usesImage` without a loadable file
    /// falls back to the flat color rather than a broken texture.
    private static func feltMaterial(for felt: FeltAppearance) -> PhysicallyBasedMaterial {
        var material = PhysicallyBasedMaterial()
        if felt.usesImage, let cgImage = UserImageStore.felt.load()?.cgImage,
           let texture = try? TextureResource(
               image: cgImage, options: .init(semantic: .color)) {
            material.baseColor = .init(tint: .white, texture: .init(texture))
            // The felt mesh outspans the photo — a UV transform tiles it at
            // the old density instead of stretching it once across.
            material.textureCoordinateTransform.scale =
                SIMD2<Float>(repeating: Bounds.feltSpan / Bounds.span)
        } else {
            material.baseColor = .init(tint: felt.color.uiColor)
        }
        material.roughness = 1.0
        return material
    }

    /// The die mesh is shared across all dice — generated once, the same
    /// caching rule the SceneKit side applies to face images.
    static let dieMesh = MeshResource.generateBox(
        width: Bounds.dieEdge, height: Bounds.dieEdge, depth: Bounds.dieEdge,
        cornerRadius: Bounds.dieEdge * 0.06, splitFaces: true)

    /// The d20's mesh, built from `Icosahedron`'s model data: flat-shaded —
    /// every face owns its three vertices — with one `perFace` material
    /// index per triangle so the twenty faces take twenty materials the
    /// way the box's split faces take six. `MeshDescriptor` texture v runs
    /// UP, opposite the image space the shared UV template is written in,
    /// so v is flipped on the way in. `try!` is safe: the descriptor is
    /// constant geometry, so a failure is a programming error the tests
    /// pin — REVIEW.md's no-force-unwrap rule is about loadable assets.
    static let d20Mesh: MeshResource = {
        var descriptor = MeshDescriptor(name: "d20")
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        for (index, face) in Icosahedron.faces.enumerated() {
            let normal = Icosahedron.normals[index]
            for (vertex, uv) in zip(
                [face.x, face.y, face.z].map { Icosahedron.vertices[$0] },
                DieFaceTexture.triangleUVs) {
                positions.append(vertex * Bounds.d20Radius)
                normals.append(normal)
                uvs.append(SIMD2(uv.x, 1 - uv.y))
            }
        }
        descriptor.positions = .init(positions)
        descriptor.normals = .init(normals)
        descriptor.textureCoordinates = .init(uvs)
        descriptor.primitives = .triangles((0..<60).map { UInt32($0) })
        descriptor.materials = .perFace((0..<20).map { UInt32($0) })
        return try! MeshResource.generate(from: [descriptor])
    }()

    /// One selector for the table dice and the preview — both must
    /// resolve a shape to the same mesh, or the editor would preview a
    /// die the table never rolls.
    static func dieMesh(for shape: DieShape) -> MeshResource {
        switch shape {
        case .d6: dieMesh
        case .d20: d20Mesh
        }
    }

    /// The preview world's staging — meter-scale like the table (die ≈ 3 cm).
    /// The camera is the parity reference: SceneKit's preview copies its
    /// 40° vertical FOV, view elevation, and the die's angular size.
    private enum Preview {
        static let cameraPosition = SIMD3<Float>(0, 0.055, 0.08)
        static let cameraFieldOfView: Float = 40
        static let keyDirection = SIMD3<Float>(0.2, 1.0, 0.15)
        static let keyIntensity: Float = 2500
        static let fillPosition = SIMD3<Float>(0, 0.15, 0.1)
        static let fillIntensity: Float = 400
        static let fillAttenuation: Float = 1
        /// Ground slab under the die — top face below the spinning die's
        /// lowest reach (the 0.03 m cube's vertex radius ≈ 0.026 about its
        /// center), so the tumble never clips; the die hovers just above
        /// and its shadow grounds it. Finite in depth so the far edge
        /// makes a horizon — SceneKit's preview floor, ÷100. Wide enough
        /// that the side edges stay out of frame.
        static let floorWidth: Float = 0.8
        static let floorDepth: Float = 0.2
        static let floorCenter = SIMD3<Float>(0, -0.032, 0.06)
        static let floorColor = UIColor(white: 0.12, alpha: 1)
        /// Inside-out backdrop dome — `applyBackdrop` swaps its material
        /// for the resolved image or leaves it black. Sized for the
        /// preview camera's 2 m far plane.
        static let domeRadius: Float = 0.6
    }

    /// The appearance editor's live preview: one die, a camera, lights —
    /// and nothing else. No physics components: a statue has no table to
    /// hit. The preview `RealityView` spins it per-frame. Lights carry the
    /// table's names so `applyLighting` reaches them.
    private func setUpPreview() {
        let camera = Entity()
        camera.components.set(PerspectiveCameraComponent(
            near: 0.001, far: 2, fieldOfViewInDegrees: Preview.cameraFieldOfView))
        camera.look(at: .zero, from: Preview.cameraPosition, relativeTo: nil)
        // `look(at:from:)` leaves this oblique downward view vertically
        // inverted — the floor lands above the die. Half-turn about the
        // view axis restores world-up, matching SceneKit's preview.
        camera.orientation *= simd_quatf(angle: .pi, axis: SIMD3<Float>(0, 0, 1))
        previewRoot.addChild(camera)

        let die = ModelEntity(
            mesh: Self.dieMesh(for: dieShape),
            materials: Self.materials(shape: dieShape,
                                      appearance: theme.appearance.die.effective))
        previewRoot.addChild(die)
        previewDie = die

        // Ground slab under the die — a floating die can't be judged.
        // Matte dark PBR so it reads as ground, not a mirror.
        var floorMaterial = PhysicallyBasedMaterial()
        floorMaterial.baseColor = .init(tint: Preview.floorColor)
        floorMaterial.roughness = 1.0
        let floor = ModelEntity(
            mesh: .generateBox(size: [Preview.floorWidth, 0.01,
                                      Preview.floorDepth]),
            materials: [floorMaterial])
        floor.position = Preview.floorCenter
        previewRoot.addChild(floor)

        let key = DirectionalLight()
        key.name = EntityName.keyLight
        key.light.intensity = Preview.keyIntensity
        // Directional lights cast by default on the table; the preview's
        // bare `DirectionalLight` needs the component asked for, same as
        // `setUpLighting`.
        key.shadow = DirectionalLightComponent.Shadow(
            maximumDistance: 1.0, depthBias: 4.0)
        key.look(at: .zero, from: Preview.keyDirection, relativeTo: nil)
        previewRoot.addChild(key)
        let fill = PointLight()
        fill.name = EntityName.fillLight
        fill.light.intensity = Preview.fillIntensity
        fill.light.attenuationRadius = Preview.fillAttenuation
        fill.position = Preview.fillPosition
        previewRoot.addChild(fill)

        // Inside-out backdrop dome — `applyBackdrop` swaps its material
        // for the resolved image or leaves it black, the same answer the
        // SceneKit preview's `scene.background` gives.
        let dome = ModelEntity(
            mesh: .generateSphere(radius: Preview.domeRadius),
            materials: [Self.domeMaterial()])
        dome.name = EntityName.backdropDome
        previewRoot.addChild(dome)

        // Same probe host as the table — `applyBackdrop` sets the shared
        // environment on both.
        let probe = Entity()
        probe.name = EntityName.iblProbe
        previewRoot.addChild(probe)
    }

    private static func makeDie(at position: SIMD3<Float>, shape dieShape: DieShape,
                                appearance: DieAppearance) -> ModelEntity {
        // `ModelEntity`, not bare `Entity`: the impulse methods
        // (`applyLinearImpulse`/`applyAngularImpulse`) hang off
        // `HasPhysicsBody`, which only the model-entity subclass conforms to.
        let die = ModelEntity(mesh: dieMesh(for: dieShape),
                              materials: materials(shape: dieShape,
                                                   appearance: appearance))
        die.position = position

        // The box's collider stays the primitive box; the d20's comes from
        // its mesh's convex hull — `generateConvex` is the documented path
        // for arbitrary geometry.
        let shape: ShapeResource = switch dieShape {
        case .d6:
            ShapeResource.generateBox(size: .init(repeating: Bounds.dieEdge))
        case .d20:
            ShapeResource.generateConvex(from: d20Mesh)
        }
        var body = PhysicsBodyComponent(
            shapes: [shape], mass: Bounds.dieMass,
            material: dieMaterial, mode: .dynamic)
        // RealityKit exposes per-body continuous collision detection — the
        // exact API SceneKit withholds. The walls' thickness is still a
        // margin, but CCD is the guarantee the SceneKit scene can't buy.
        body.isContinuousCollisionDetectionEnabled = true
        body.linearDamping = PhysicsTune.linearDamping
        body.angularDamping = PhysicsTune.angularDamping
        die.components.set(body)
        die.components.set(CollisionComponent(shapes: [shape]))
        // Velocity lives on the motion component — added so `update` can
        // *read* rest, not just so impulses can write motion.
        die.components.set(PhysicsMotionComponent())
        return die
    }

    /// One material per part in the mesh's own order — derived from
    /// geometry, never assumed (the M5 rule, kept). A split-faces box has
    /// one part per face and so does the d20's perFace mesh; each part's
    /// centroid direction resolves to a face value via
    /// `DieFace.value(facing:)` — the same authority the reported face-up
    /// value uses.
    static func materials(shape: DieShape,
                          appearance: DieAppearance) -> [any RealityKit.Material] {
        slotFaceValues(shape: shape).map { value in
            value > 0 ? faceMaterial(value, shape: shape, appearance: appearance)
                      : PhysicallyBasedMaterial()
        }
    }

    /// Face value per material slot — the centroid resolution
    /// `materials` uses, shared so the mirror copies bind the same
    /// slot→face mapping and can never disagree with the die they
    /// reflect. 0 marks a slot no mesh part claimed.
    static func slotFaceValues(shape: DieShape) -> [Int] {
        let mesh = dieMesh(for: shape)
        var values = [Int](repeating: 0, count: mesh.expectedMaterialCount)
        for model in mesh.contents.models {
            for part in model.parts {
                guard part.materialIndex < values.count else { continue }
                values[part.materialIndex] = DieFace.value(
                    facing: centroid(of: part), shape: shape)
            }
        }
        return values
    }

    /// Reflection translation (M12). iOS RealityKit has no planar
    /// reflection pass, so the felt's mirror is the oldest trick in
    /// real-time graphics: a mirrored copy of each die drawn *over* the
    /// opaque felt — the copies carry the dial as their alpha, so the
    /// composite is `copy × dial + felt × (1 − dial)` where a copy is and
    /// untouched felt elsewhere, the same composite SceneKit's floor
    /// performs. Copies are *unlit* because a lit copy sits in its own
    /// die's shadow and renders black. Rejected: a see-through felt over
    /// an opaque twin — the twin still receives the dice's shadow 23 cm
    /// under the surface, and through the cloth that reads as a shadow
    /// floating under a solid mirror. Rejected: an IBL-only sheen
    /// (roughness from the dial) — it never reflects the dice, reads as a
    /// dielectric's 4% from our mostly top-down camera, and without a
    /// backdrop image there is no probe to reflect at all.
    private enum Mirror {
        /// Brightness of the unlit copies — a reflection reads dimmer than
        /// its object, and the key light's shaded faces average well under
        /// white.
        static let tint: CGFloat = 0.75
        /// The felt paints first inside the sort group, every copy over it.
        static let feltOrder: Int32 = 0
        static let copyOrder: Int32 = 1
    }

    /// The copies' draw order (M12): a `.postPass` group draws its members'
    /// color in `order`, depth afterwards — so draw order beats depth among
    /// them, and a copy that physically sits under the felt paints on top of
    /// it. Nothing else joins the group: the dice keep normal depth testing
    /// against it, so a die still hides the copy under it.
    static let mirrorSortGroup = ModelSortGroup(depthPass: .postPass)

    /// Unlit twins of the face materials at the dial's alpha, culled
    /// *front*: `MirrorPose.scale` flips the winding, and with default
    /// culling the copy renders inside-out — solid-looking, only the pip
    /// values give it away (measured: the copy showed its die's top value
    /// instead of the opposite face). Takes the dice's materials rather
    /// than rebuilding them — the unlit copies reuse the same
    /// `TextureResource`s, so a slider tick's `applyAppearance` doesn't
    /// mint six textures again. The tint carries the source material's own
    /// color dimmed: when a face has no texture its material tints the
    /// face color, and the copy must show that color at `tint`, not gray.
    ///
    /// Emission (TD-13): an unlit material has no emissive channel, so a
    /// glowing die's copy would show plain pips. When the appearance
    /// emits, `DieFaceTexture.mirrorImages` bakes base + glow into one
    /// texture per face and the copy binds that instead — minting
    /// composites per `applyAppearance`, the same cost class the dice's
    /// own materials already pay. No emission keeps the reuse path.
    static func mirrorMaterials(of materials: [any RealityKit.Material],
                                appearance: DieAppearance, shape: DieShape,
                                reflectivity: Double) -> [any RealityKit.Material] {
        // Invisible mirrors don't earn baked composites — reflectivity 0
        // disables every copy, so skip the 20-bitmap bake entirely.
        let composites = reflectivity > 0
            ? DieFaceTexture.mirrorImages(for: appearance, shape: shape)
            : nil
        let values = composites == nil ? nil : slotFaceValues(shape: shape)
        // Glass dice draw both windings, so their reflections must too —
        // far-side ink reads through the near side's translucent body.
        let doubleSided = appearance.translucency > 0
        return materials.enumerated().map { index, material in
            var unlit = UnlitMaterial()
            unlit.blending = .transparent(
                opacity: .init(floatLiteral: Float(reflectivity)))
            unlit.faceCulling = doubleSided ? .none : .front
            if let composites, let values, index < values.count,
               values[index] > 0,
               let cgImage = composites[values[index] - 1].cgImage,
               let texture = try? TextureResource(
                   image: cgImage, options: .init(semantic: .color)) {
                unlit.color = .init(tint: UIColor(white: Mirror.tint, alpha: 1),
                                    texture: .init(texture))
                return unlit
            }
            let base = material as? PhysicallyBasedMaterial
            unlit.color = .init(tint: Self.dimmed(base?.baseColor.tint),
                                texture: base?.baseColor.texture)
            return unlit
        }
    }

    /// `color` × `Mirror.tint` per channel — `.white` converts to the flat
    /// gray the copies always wore, a tinted face color dims proportionally.
    private static func dimmed(_ color: UIColor?) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        (color ?? .white).getRed(&r, green: &g, blue: &b, alpha: &a)
        return UIColor(red: r * Mirror.tint, green: g * Mirror.tint,
                       blue: b * Mirror.tint, alpha: a)
    }

    /// Scale, conjugated rotation and reflected position together — the
    /// reflected position alone would show an unmirrored die, pips on the
    /// wrong faces. The mirror plane is the felt's *drawn* top
    /// (`floorY - feltDrop`), not the physics contact plane: reflecting
    /// across `floorY` would leave each copy's top face coplanar with its
    /// die's resting bottom face — the same z-fight TD-20 fixes on the
    /// felt (the copy's top then lands `feltDrop` under the cloth, where
    /// a reflection belongs).
    static func mirrorTransform(for die: Entity) -> Transform {
        Transform(scale: MirrorPose.scale,
                  rotation: MirrorPose.orientation(die.orientation),
                  translation: MirrorPose.position(
                    die.position, planeY: Bounds.floorY - Bounds.feltDrop))
    }

    /// Each copy follows its die every frame — RealityKit owns the die's
    /// transform (physics), so the mirror is derived, never simulated.
    /// Disabled copies follow too: the dial turning them on mid-session
    /// must not flash a copy at a stale pose for a frame.
    func syncMirrors() {
        for (die, mirror) in zip(dice, mirrors) {
            mirror.transform = Self.mirrorTransform(for: die)
        }
    }

    private static func faceMaterial(_ value: Int, shape: DieShape,
                                     appearance: DieAppearance) -> PhysicallyBasedMaterial {
        var material = PhysicallyBasedMaterial()
        if let image = DieFaceTexture.images(for: appearance,
                                             shape: shape)[value - 1].cgImage,
           let texture = try? TextureResource(
               image: image, options: .init(semantic: .color)) {
            material.baseColor = .init(tint: .white,
                                       texture: .init(texture))
        } else {
            // Texture generation shouldn't sink the die — fall back to the
            // flat face color; the die is still playable.
            material.baseColor = .init(tint: appearance.faceColor.uiColor)
        }
        material.roughness = .init(floatLiteral: Float(appearance.roughness))
        material.metallic = .init(floatLiteral: Float(appearance.metalness))
        material.clearcoat = .init(floatLiteral: Float(appearance.clearcoat))
        // Glass (M13): the opacity slot takes the face alpha as its own
        // grayscale map — the sampler reads a color channel, not alpha
        // (measured; Design.md, "Glass dice") — and both faces draw so
        // the far side's ink reads through.
        if appearance.translucency > 0,
           let cgImage = DieFaceTexture.opacityImages(
               for: appearance, shape: shape)[value - 1].cgImage,
           let opacity = try? TextureResource(
               image: cgImage, options: .init(semantic: .raw)) {
            material.blending = .transparent(
                opacity: .init(scale: 1, texture: .init(opacity)))
            material.faceCulling = .none
        }
        // Emission is a texture here too, with `emissiveIntensity` carrying
        // the peak — the same split as the SceneKit `emission` channel.
        // The color parameter must stay unset: a non-black `EmissiveColor`
        // color adds a flat wash on top of the texture rather than tinting
        // it (verified on-device — `color: .white` whites out the face).
        if let emissionImages = DieFaceTexture.emissionImages(for: appearance,
                                                              shape: shape),
           let cgImage = emissionImages[value - 1].cgImage,
           let texture = try? TextureResource(
               image: cgImage, options: .init(semantic: .color)) {
            material.emissiveColor = .init(texture: .init(texture))
            material.emissiveIntensity = Float(appearance.emission.intensity)
        }
        return material
    }

    /// Mean position of a mesh part's vertices — for a split-faces box part,
    /// that's a point on the face, so its direction from the origin *is* the
    /// face normal. Same centroid trick as the SceneKit path's `meanVertex`.
    /// Internal so tests can pin the part→face mapping.
    static func centroid(of part: MeshResource.Part) -> SIMD3<Float> {
        var sum = SIMD3<Float>.zero
        var count = 0
        for position in part.positions {
            sum += position
            count += 1
        }
        return count == 0 ? .zero : sum / Float(count)
    }
}
