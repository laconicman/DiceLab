import os
import SceneKit

/// Scene construction, kept out of the main file: how the table is built
/// changes with milestones, what the controller exposes should not.
extension DiceTableController {

    func setUpScene() {
        // Halved timestep because SceneKit exposes no usable per-body
        // continuous collision detection (the API exists but is
        // sphere-shapes-only) — sub-stepping is the mitigation for fast
        // dice tunneling. Pace arrives via `applyDynamics` below.
        scene.physicsWorld.timeStep = 1.0 / 120.0
        // Contact callbacks → haptics (M4). Only the dice opted into
        // contactTestBitMask, so every reported contact involves a die.
        scene.physicsWorld.contactDelegate = self
        setUpCamera()
        setUpLighting()
        setUpTable()
        spawnDice(dieCount)
        applyDynamics()
        setUpPreview()
        // Dice and felt already read the stored appearance at build —
        // the lighting rig is the one piece that waits for this pass.
        applyLighting(theme.appearance.lighting, in: scene.rootNode)
        applyLighting(theme.appearance.lighting, in: previewScene.rootNode)
        applyBackdrop(theme.appearance.backdrop)
    }

    /// The camera's rest pose: 20 units up, tilted straight down, slightly
    /// viewer-ward in z. `axis` is the direction fitting slides along —
    /// straight up — so a fitted camera always looks directly at the
    /// cluster centroid without ever re-aiming (fixed orientation, no
    /// gimbal edge cases from `look(at:)` near vertical).
    private enum CameraHome {
        static let position = SIMD3<Float>(0, 20, 2)
        static let axis = SIMD3<Float>(0, 1, 0)
        /// Straight-down pose — the `rotation` vector at setup as a quat.
        /// Damped back toward on every fitted frame so an orbit the user
        /// took between rolls unwinds instead of lingering.
        static let orientation = simd_quaternion(-Float.pi / 2,
                                                 SIMD3<Float>(1, 0, 0))
    }

    /// Scripted-fit tuning (M9b). `speed` is the gate: above it dice are
    /// flying and the camera holds home; below it the camera fits. In
    /// SceneKit physics units — a fresh impulse is ~20 u/s, settle sits at
    /// ~0, so anything under a few units/s means "final tumbling."
    private enum Fit {
        static let speed: Float = 4
        /// Re-flight bar — twice `speed`. The armed fit's frozen target
        /// goes stale if dice genuinely re-accelerate (a fall re-feeding
        /// gravity past the creep band), so the gate releases and the
        /// camera goes home until they slow again. The band keeps
        /// threshold hover from flapping the target — the regression the
        /// arm latch was built for.
        static let reflight: Float = speed * 2
        /// Dwell below `speed` before the fit arms — seconds of capped
        /// frame dt (`Fit.maxDt`), so hitches under-count and the arm
        /// lands later, never sooner. At slow paces the creep phase
        /// runs long; arming the instant the dice dip under `speed`
        /// read as the camera catching them mid-roll (device pass).
        static let armDelay: Float = 0.5
        /// Per-axis breathing room: a die's silhouette half-diagonal
        /// (~2.6 for the 3-unit box) plus ~2 units of visible felt, so
        /// the extreme die sits well inside the frame instead of flush
        /// against it.
        static let padding: Float = 4.5
        /// Never zoom closer than this — the floor keeps a compact
        /// cluster (or a lone die) from filling the screen; at this range
        /// a die is ~a quarter of the viewport width. The far cap isn't a
        /// constant: it's "the widest cluster the volume can hold,"
        /// computed per-frame. The box is centered on the cluster
        /// midpoint, and each axis's worst case is a die center pinned at
        /// that wall — half-extent + padding.
        static let minDistance: Float = 22
        static var volumeExtents: SIMD2<Float> {
            .init(Bounds.halfX + padding, Bounds.halfZ + padding)
        }
        /// Exponential damp rate: ~99% converged in one second, and tracks
        /// a moving target without animation restarts.
        static let rate: Float = 5
        /// Converged-pose epsilon — a fraction of a die's edge (3 units).
        static let epsilon: Float = 0.05
        /// A paused renderer resumes with the whole pause inside `dt`
        /// (damp ≈ 1 → snap). Capping at 100 ms keeps resumes gliding.
        static let maxDt: Float = 0.1
    }

    /// Per-frame camera framing, called from the renderer hop. The target
    /// flips between the home pose (dice flying, or nothing rolled yet)
    /// and the fitted pose (dice slow or settled — the "stay fitted" end
    /// state), and the damped position glides between them — the easing
    /// chain emerges from the target selection, no explicit animations.
    /// Once the fitted pose converges after a settle, `fitConverged`
    /// latches and the fit stops writing — the orbit gesture is then free
    /// instead of fighting a per-frame write.
    ///
    /// Returns whether the camera is still en route — the delegate uses
    /// it to keep the event-driven `SCNView` drawing until the glide
    /// lands (see the call site). `false` when the fit is off, latched,
    /// or the camera already sits on the current target.
    @discardableResult
    func updateCameraFit(now: TimeInterval) -> Bool {
        // dt bookkeeping runs unconditionally: early-returning on a
        // disabled fit would leave `lastFitTime` stale, and re-enabling
        // would then snap (huge dt → damp ≈ 1) instead of gliding.
        let dt = min(lastFitTime.map { Float(now - $0) } ?? 0, Fit.maxDt)
        lastFitTime = now
        guard cameraFitEnabled, !fitConverged,
              let camera = cameraNode else { return false }

        let positions = dice.map { $0.presentation.simdPosition }
        // `SCNPhysicsBody.velocity` reads zero when sampled from this
        // main-actor hop — observed (0,0,0) throughout a visibly flying
        // roll; the solver only syncs velocities inside its own callbacks.
        // Speed comes from presentation deltas instead: dt is render-time,
        // so dividing by dt × world speed yields solver units — the same
        // scale `Fit.speed` is written in.
        var fastest: Float = 0
        if dt > 0, lastFitPositions.count == positions.count {
            let simDt = dt * Float(scene.physicsWorld.speed)
            for (i, position) in positions.enumerated() {
                let speed = simd_distance(position, lastFitPositions[i]) / simDt
                fastest = max(fastest, speed)
            }
        }
        lastFitPositions = positions
        let box = CameraFit.boundingBox(of: positions, padding: Fit.padding)
        let fov = camera.camera?.fieldOfView ?? 60
        let maxDistance = CameraFit.requiredDistance(
            xExtent: Fit.volumeExtents.x, zExtent: Fit.volumeExtents.y,
            verticalFieldOfView: Float(fov),
            aspect: Float(viewAspect))
        // The speed gate is one-way per roll against threshold hover —
        // but `CameraFit.Gate` freezes the box at the arm edge so the
        // damped glide has a static destination: the live box kept moving
        // under creeping dice and `fitConverged` never landed (TD-19).
        // `reflight` still releases it on genuine re-acceleration. Once
        // `isRolling` clears the live box is the target again — resting
        // dice make it static, and it frames the true rest cluster.
        let liveFit = CameraFit.FitTarget(center: box.center, extents: box.extents)
        fitGate.update(isRolling: isRolling, fastest: fastest, dt: dt,
                       speed: Fit.speed, reflight: Fit.reflight,
                       armDelay: Fit.armDelay, liveBox: liveFit)
        // Only reach for the cluster once the dice are nearly down; while
        // they fly (or before the first roll) the target is simply home.
        let fitting = !positions.isEmpty && (!isRolling || fitGate.armed)
        let fitted = fitGate.target(isRolling: isRolling, liveBox: liveFit)
        // Distance derives from whichever box is selected — the frozen
        // extents with the *live* aspect, so a mid-roll rotation can't
        // strand a stale zoom.
        var distance = CameraFit.requiredDistance(
            xExtent: fitted.extents.x, zExtent: fitted.extents.y,
            verticalFieldOfView: Float(fov),
            aspect: Float(viewAspect))
        distance = min(max(distance, Fit.minDistance), maxDistance)
        let target = fitting
            ? fitted.center + CameraHome.axis * distance
            : CameraHome.position
        // A NaN transform blanks the frame *permanently* — the damp can't
        // recover because NaN + x = NaN. Snap back to sanity instead.
        if !camera.simdPosition.x.isFinite {
            camera.simdPosition = CameraHome.position
        }
        // Settled + arrived: snap the last fraction of a unit and hand the
        // camera back to the user. Only when not rolling — dice may still
        // drift while `isResting` hasn't flipped yet.
        if !isRolling, fitting,
           simd_distance(camera.simdPosition, target) < Fit.epsilon,
           abs(simd_dot(camera.simdOrientation, CameraHome.orientation)) > 0.9999 {
            camera.simdPosition = target
            camera.simdOrientation = CameraHome.orientation
            orbitPivot = fitted.center
            fitConverged = true
            // `-orbit`: swing to the capture elevation now that the pivot is
            // known — and ask for one more frame, or the event-driven view
            // never draws the parked pose.
            if let degrees = DevFlags.orbitElevation {
                park(camera, atElevationDegrees: Float(degrees))
                return true
            }
            return false
        }
        camera.simdPosition = CameraFit.damp(
            camera.simdPosition, toward: target, rate: Fit.rate, dt: dt)
        // Orientation is never the fit's knob — the axis is fixed — but
        // the user may have orbited between rolls; ease that back too.
        // `CameraFit.damp` guards the identical-quat NaN `simd_slerp` hits.
        camera.simdOrientation = CameraFit.damp(
            camera.simdOrientation, toward: CameraHome.orientation,
            rate: Fit.rate, dt: dt)
        // A settled-but-unlatched fit must keep asking for frames: the
        // damp can carry the camera across epsilon inside one step —
        // above it at the latch check, below it at this return — and a
        // sleeping view would never re-run the check, leaving
        // `fitConverged` unset (orbit locked) until the next roll. While
        // rolling the epsilon return stands: physics keeps the pump
        // alive, and a camera parked on the frozen target shouldn't hold
        // it open.
        if !isRolling, fitting { return true }
        return simd_distance(camera.simdPosition, target) > Fit.epsilon
            || abs(simd_dot(camera.simdOrientation, CameraHome.orientation)) <= 0.9999
    }

    /// Throw-feel tuning (see `RollDynamics`). Numbers are sim-space:
    /// `speed` is pure playback rate (a 24 u/s impulse stays 24 u/s in the
    /// solver at any pace), and Bullet damping decays per *simulated*
    /// second — so pace moves the wall-clock playback without touching
    /// the trajectory, and viscosity moves the trajectory without
    /// touching the rate. Baselines reproduce the pre-slider feel.
    enum Dynamics {
        /// Ancestors' tuning: 3× real time reads as a snappier roll.
        static let baselineSpeed: Double = 3
        /// `SCNPhysicsBody.damping`/`angularDamping` defaults, made explicit.
        static let baselineDamping: CGFloat = 0.1
        /// Per-unit drag gain: viscosity 1 → damping 0.35 (≈35% velocity
        /// shed per sim-second), the dial's 2 → 0.6 — heavy air, but the
        /// felt still does most of the stopping.
        static let viscosityGain: CGFloat = 0.25
    }

    /// Re-tunes the live world in place — `speed` is a plain property
    /// assignment even mid-roll; damping writes are per-body, so fresh
    /// dice get it from `respawnDice`'s post-spawn call.
    func applyDynamics() {
        let pace = DevFlags.paceOverride ?? dynamics.pace
        scene.physicsWorld.speed = Dynamics.baselineSpeed * pace
        let damping = Dynamics.baselineDamping + Dynamics.viscosityGain * dynamics.viscosity
        for die in dice {
            die.physicsBody?.damping = damping
            die.physicsBody?.angularDamping = damping
        }
    }

    private func setUpCamera() {
        let camera = SCNNode()
        camera.camera = SCNCamera()
        // The fit can retreat the camera ~150 units out in a narrow
        // viewport; the default zFar (100) would clip the dice itself.
        camera.camera?.zFar = 300
        // Top-down view onto the table: 20 units up, tilted straight down.
        camera.position = SCNVector3(CameraHome.position)
        camera.rotation = SCNVector4(x: 1, y: 0, z: 0, w: -.pi / 2)
        scene.rootNode.addChildNode(camera)
        cameraNode = camera
    }

    /// Custom-orbit tuning (M11) — same `degreesPerPoint` as RealityKit so
    /// the feel ports; `radiusRange` is the SceneKit (×100) analogue of
    /// RealityKit's 0.08…2.0 m.
    private enum Orbit {
        static let degreesPerPoint: Float = 0.2
        static let radiusRange: ClosedRange<Float> = 8...200
    }

    /// One-finger drag, in points since the last event. Ignored while the
    /// fit owns the camera — same gate as the RealityKit twin. Both deltas
    /// read negative so the scene follows the finger (right/down drag →
    /// camera rotates the opposite way about the pivot).
    func orbit(by delta: CGSize) {
        guard let camera = orbitableCamera else { return }
        let perPoint = Orbit.degreesPerPoint * .pi / 180
        let pose = CameraOrbit.orbit(
            CameraOrbit.pose(of: camera.presentation.simdPosition,
                             about: orbitPivot),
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

    /// Pinch: magnification >1 pulls the camera closer.
    func dolly(by scale: CGFloat) {
        guard let camera = orbitableCamera, scale.isFinite, scale > 0
        else { return }
        let pose = CameraOrbit.orbit(
            CameraOrbit.pose(of: camera.presentation.simdPosition,
                             about: orbitPivot),
            azimuthDelta: 0, elevationDelta: 0,
            radiusScale: 1 / Float(scale), radiusRange: Orbit.radiusRange)
        if DevFlags.cameraLog {
            print(String(format: "[DiceLab] dolly x%.3f -> r=%.3f", scale, pose.radius))
        }
        place(camera, at: pose)
    }

    /// The camera, if the user may move it right now: control on, and the
    /// fit either off or latched. Mirror of RealityKit's guard.
    private var orbitableCamera: SCNNode? {
        guard cameraControlEnabled, fitConverged || !cameraFitEnabled
        else { return nil }
        return cameraNode
    }

    private func place(_ camera: SCNNode, at pose: CameraOrbit.Pose) {
        let position = CameraOrbit.position(of: pose, about: orbitPivot)
        guard position.x.isFinite, position.y.isFinite,
              position.z.isFinite else { return }
        camera.simdPosition = position
        camera.look(at: SCNVector3(orbitPivot),
                    up: SCNVector3(0, 1, 0),
                    localFront: SCNVector3(0, 0, -1))
    }

    /// `-orbit` park: re-aim the converged camera at `degrees` elevation
    /// about the current pivot — same math the drag gesture runs through.
    private func park(_ camera: SCNNode, atElevationDegrees degrees: Float) {
        let pose = CameraOrbit.pose(of: camera.simdPosition, about: orbitPivot)
        place(camera, at: CameraOrbit.orbit(
            pose, azimuthDelta: 0, elevationDelta: degrees * .pi / 180 - pose.elevation,
            radiusScale: 1, radiusRange: Orbit.radiusRange))
    }

    /// `-boundsProbe` diagnostics: flags the first position a die is seen
    /// outside the play volume (naming the face it crossed) and dumps rest
    /// positions at settle.
    private static let probeLog = Logger(subsystem: "DiceLab", category: "bounds")

    func probeBounds() {
        guard DevFlags.boundsProbe else { return }
        for (i, die) in dice.enumerated() {
            let p = die.presentation.simdPosition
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
            let p = die.presentation.simdPosition
            Self.probeLog.notice("rest: die \(i) at \(p.x),\(p.y),\(p.z)")
            print("[DiceLab] rest: die \(i) at \(p.x),\(p.y),\(p.z)")
        }
    }

    /// Nodes the appearance pass reaches for by name — the alternative is
    /// stored refs on the main class, and a name is honest enough for three
    /// fixed nodes.
    private enum NodeName {
        static let felt = "felt"
        static let feltSurface = "feltSurface"
        static let keyLight = "keyLight"
        static let fillLight = "fillLight"
    }

    private func setUpLighting() {
        // Key light: one point source casting soft shadows — shadowRadius
        // blurs the shadow map at lookup, cheaper than a shadow map upscale.
        let key = SCNNode()
        key.name = NodeName.keyLight
        key.light = SCNLight()
        key.light?.type = .omni
        key.light?.castsShadow = true
        key.light?.shadowRadius = 6
        key.light?.shadowColor = UIColor.black.withAlphaComponent(0.5)
        key.position = SCNVector3(x: 0, y: 20, z: 10)
        scene.rootNode.addChildNode(key)

        // Fill light: flat ambient so the shadow sides aren't pitch black.
        let fill = SCNNode()
        fill.name = NodeName.fillLight
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.color = UIColor(white: 0.35, alpha: 1)
        scene.rootNode.addChildNode(fill)
    }

    /// The box the dice play in: floor, four walls, ceiling. The table is a
    /// *static* body — immovable geometry, cheaper than the ancestors'
    /// kinematic choice (kinematic is for objects moved by code).
    /// Inner faces of the play volume, plus collider dimensions. `Float`
    /// because `SCNVector3` fields are — geometry inits want `CGFloat`.
    private enum Bounds {
        static let halfX: Float = 10     // x ∈ −10…10
        static let halfZ: Float = 15     // z ∈ −15…15
        static let floorY: Float = -8
        static let ceilingY: Float = 12
        static let thickness: Float = 4
        static let span: Float = 60
        /// The felt's visible reach — far past the fitted camera's max
        /// retreat (`Fit.volumeRadius` ≈ 90), so its rim can never enter
        /// the frame. The "infinite table": geometry ends past visibility;
        /// the omni's falloff has already dimmed it to black out there.
        static let feltSpan: Float = 500
        /// How far the *drawn* felt top sits under the physics contact
        /// plane: a resting die's bottom face and a coplanar felt top
        /// z-fight, and M13's translucent body lets the shimmer read
        /// through the glass (TD-20). Only `feltSurface` drops — the
        /// collider keeps `floorY` — and 0.05 units ≈ 0.5 mm on a 30 mm
        /// die: enough to split the depth values and absorb brief
        /// impact penetration, too small to see at rest.
        static let feltDrop: Float = 0.05
        /// The d20's circumradius — face-to-face ≈ 3.2 against the cube's
        /// 3, so the shapes read as the same size while the 4-unit
        /// vertex-to-vertex span stays under the cube's 5.2 diagonal that
        /// spawn spacing and camera fit already accommodate.
        static let d20Radius: Float = 2
    }

    /// Reflection translation (M12). SceneKit has a planar reflection of
    /// its own — `SCNFloor` renders the scene mirrored into an offscreen
    /// buffer and blends it over the material by `reflectivity` — but the
    /// pass lives as long as the geometry does: at reflectivity 0 it logs
    /// "Pass FloorPass is not linked to the rendering graph" every frame
    /// (TD-4; re-measured on the iOS 27 simulator: 152 lines in 10 s at 0,
    /// none at 0.5). So the dial picks the geometry — matte felt is the
    /// thin box, reflective felt the floor. Falloff stays off: the
    /// RealityKit mirror has no depth falloff, and one dial must read the
    /// same on both engines.
    private enum Reflection {
        /// World units per `SCNFloor` texture repeat with no transform —
        /// measured offscreen with a checker under an orthographic camera:
        /// the floor's UVs aren't the mesh's (it's a unit quad the shader
        /// stretches), they run one unit per 100 world units.
        static let floorUVPeriod: Float = 100
        /// One tile per `span` on either geometry, so a photo felt keeps
        /// its tiling across the swap: the floor needs `period / span`,
        /// the box's 0…1 face UVs need `feltSpan / span`. The floor's is
        /// negative on both axes — its UVs run 180° to the box's top face
        /// (captured: the same photo upright on the box, inverted on the
        /// floor), and the box is what photo felt has looked like since M9d.
        static var floorUVScale: Float { -floorUVPeriod / Bounds.span }
        static var boxUVScale: Float { Bounds.feltSpan / Bounds.span }
    }

    private static func makeFeltMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.roughness.contents = NSNumber(1) // matte felt
        material.specular.contents = UIColor.black
        material.diffuse.wrapS = .repeat
        material.diffuse.wrapT = .repeat
        material.diffuse.mipFilter = .linear
        return material
    }

    /// Re-skins the felt — photo or color, and the reflection dial, which
    /// swaps the surface geometry at zero (see `Reflection`). The one
    /// material instance survives the swap, so every face of the box shares it.
    private func applyFelt(_ felt: FeltAppearance) {
        guard let surface = scene.rootNode.childNode(withName: NodeName.feltSurface, recursively: true) else { return }
        let material = surface.geometry?.firstMaterial ?? Self.makeFeltMaterial()
        let reflective = felt.reflectivity > 0
        if surface.geometry == nil || reflective != (surface.geometry is SCNFloor) {
            if reflective {
                let floor = SCNFloor()
                floor.materials = [material]
                surface.geometry = floor
                // The floor plane is its node's local y = 0, and the parent
                // sits half a thickness under the contact plane — minus the
                // felt drop, so the drawn surface stops sharing the die's
                // resting plane (TD-20). The collider is untouched: it
                // hangs off `floor`, not this child.
                surface.position.y = Bounds.thickness / 2 - Bounds.feltDrop
            } else {
                let box = SCNBox(width: CGFloat(Bounds.feltSpan), height: CGFloat(Bounds.thickness),
                                 length: CGFloat(Bounds.feltSpan), chamferRadius: 0)
                box.materials = Array(repeating: material, count: 6)
                surface.geometry = box
                surface.position.y = -Bounds.feltDrop
            }
        }
        (surface.geometry as? SCNFloor)?.reflectivity = CGFloat(felt.reflectivity)
        material.diffuse.contents = (felt.usesImage ? UserImageStore.felt.load() : nil) ?? felt.color.uiColor
        let uvScale = reflective ? Reflection.floorUVScale : Reflection.boxUVScale
        material.diffuse.contentsTransform = SCNMatrix4MakeScale(uvScale, uvScale, 1)
    }

    private func setUpTable() {
        // The felt node is the physics anchor only — it carries no geometry.
        // The visual surface is its child `feltSurface`, whose geometry
        // `applyFelt` picks per the reflection dial (see `Reflection`).
        let floor = SCNNode()
        floor.name = NodeName.felt
        // Same convention as the walls: center sits half a thickness below,
        // so the top face lands exactly on floorY — the contact plane the
        // dice rest on is unchanged.
        floor.position.y = Bounds.floorY - Bounds.thickness / 2
        // The *visual* felt outspans the play volume; the collider stays
        // table-sized — `shape: nil` would derive a 500-unit floor body
        // from the node's geometry.
        floor.physicsBody = .tableBody(shape: SCNPhysicsShape(
            geometry: SCNBox(width: CGFloat(Bounds.span),
                             height: CGFloat(Bounds.thickness),
                             length: CGFloat(Bounds.span), chamferRadius: 0)))
        let surface = SCNNode()
        surface.name = NodeName.feltSurface
        floor.addChildNode(surface)
        scene.rootNode.addChildNode(floor)
        applyFelt(theme.appearance.felt)

        // Thin boxes, not the ancestors' oriented planes: an axis-aligned box
        // needs no orientation math at all — `reposition`'s arbitrary-normal
        // matrix dance earns nothing here. But a box collider is *finite*, so
        // thickness matters: a die takes ~24 units/s of impulse (mass 1.0,
        // measured), and a solver step can carry it ~1 unit — 4 units of
        // thickness is a margin, not a guarantee. What bounds the speed is
        // `roll()` clearing velocity before each impulse.
        // Invisible colliders done the safe way: a node with no geometry
        // renders nothing, and the body carries an explicit shape instead of
        // deriving one. `isHidden` was measured to drop the static bodies
        // from the simulation on current SDKs (dice escaped every face —
        // see PR notes), so visibility and collision stay decoupled by
        // construction rather than by flag.
        func bound(_ size: SCNVector3, at position: SCNVector3) {
            let node = SCNNode()
            node.position = position
            node.physicsBody = .tableBody(shape: SCNPhysicsShape(
                geometry: SCNBox(
                    width: CGFloat(size.x), height: CGFloat(size.y),
                    length: CGFloat(size.z), chamferRadius: 0)))
            scene.rootNode.addChildNode(node)
        }

        // Each center sits half a thickness outside its inner face, so the
        // faces land exactly on the declared volume — and the spans pad past
        // the corners and the ceiling's top face.
        let wallY = (Bounds.floorY + Bounds.ceilingY) / 2
        bound(SCNVector3(Bounds.span, Bounds.thickness, Bounds.span),
              at: SCNVector3(0, Bounds.ceilingY + Bounds.thickness / 2, 0)) // ceiling
        bound(SCNVector3(Bounds.thickness, Bounds.span, Bounds.span),
              at: SCNVector3(Bounds.halfX + Bounds.thickness / 2, wallY, 0))  // +x wall
        bound(SCNVector3(Bounds.thickness, Bounds.span, Bounds.span),
              at: SCNVector3(-Bounds.halfX - Bounds.thickness / 2, wallY, 0)) // −x wall
        bound(SCNVector3(Bounds.span, Bounds.span, Bounds.thickness),
              at: SCNVector3(0, wallY, Bounds.halfZ + Bounds.thickness / 2))  // +z wall
        bound(SCNVector3(Bounds.span, Bounds.span, Bounds.thickness),
              at: SCNVector3(0, wallY, -Bounds.halfZ - Bounds.thickness / 2)) // −z wall
    }

    /// Internal (not private) so the main file's `respawnDice` can rebuild —
    /// scene construction lives here, roll-state bookkeeping lives there.
    func spawnDice(_ count: Int) {
        for position in Self.spawnPositions(count: count, shape: dieShape) {
            let die = Self.makeDie(at: position, shape: dieShape,
                                   appearance: theme.appearance.die.effective)
            dice.append(die)
            scene.rootNode.addChildNode(die)
        }
    }

    /// Spawn geometry: dice spread across `span` units of table width,
    /// never farther apart than `maxSpacing` (sparse sets stay clustered).
    private enum Spawn {
        static let span: Float = 16
        static let maxSpacing: Float = 4.5
        /// At six dice the row's 3.2-unit x spacing is tighter than a
        /// radius-2 d20's ~3.4-unit x footprint (half-extent 2φ/√(1+φ²)
        /// ≈ 1.70), and the ±10 wall can't widen the row — so a multi-die
        /// d20 row zig-zags in z instead: neighbours land √(3.2² + 4²)
        /// ≈ 5.1 apart, past the 4-unit diameter in any orientation.
        static let d20Stagger: Float = 2
    }

    /// Spawn slots centered on the table midline, evenly spread across the
    /// play volume's width; a lone die or a cube row stays on z = 0.
    /// Static and pure so tests can pin the geometry.
    static func spawnPositions(count: Int, shape: DieShape) -> [SCNVector3] {
        guard count > 0 else { return [] }
        let spacing = min(Spawn.maxSpacing, Spawn.span / Float(max(count - 1, 1)))
        let first = -spacing * Float(count - 1) / 2
        return (0..<count).map {
            let stagger = shape == .d20 && count > 1
                ? ($0.isMultiple(of: 2) ? Spawn.d20Stagger : -Spawn.d20Stagger)
                : 0
            return SCNVector3(first + spacing * Float($0), 0, stagger)
        }
    }

    /// Re-skins the whole table in place — dice, felt, and lighting preset.
    /// The derived material mapping makes the die swap a straight
    /// reassignment; felt and lights are found by name.
    func applyAppearance() {
        let appearance = theme.appearance
        let dieAppearance = appearance.die.effective
        for die in dice {
            guard let geometry = die.geometry else { continue }
            geometry.materials = DieFaceTexture.materials(
                for: geometry, shape: dieShape, appearance: dieAppearance)
        }
        if let geometry = previewDie?.geometry {
            geometry.materials = DieFaceTexture.materials(
                for: geometry, shape: dieShape, appearance: dieAppearance)
        }
        applyFelt(appearance.felt)
        applyLighting(appearance.lighting, in: scene.rootNode)
        applyLighting(appearance.lighting, in: previewScene.rootNode)
        applyBackdrop(appearance.backdrop)
    }

    /// SceneKit's backdrop is two scene properties, and the same image
    /// serves both: `background` is the visible backdrop, and
    /// `lightingEnvironment` accepts the *same LDR image* as an IBL source
    /// (it would take an .hdr for true HDR probes, but LDR is legal — the
    /// light just lacks over-range dynamic range). RealityKit needs a dome
    /// mesh and an async EnvironmentResource build for the same two lines'
    /// worth of effect — the asymmetry is the M9d lesson, recorded in
    /// Design.md.
    private func applyBackdrop(_ backdrop: BackdropAppearance) {
        guard backdrop != appliedBackdrop else { return }
        appliedBackdrop = backdrop
        let image = BackdropImage.resolve(backdrop)
        scene.background.contents = image ?? UIColor.black
        scene.lightingEnvironment.contents = image
        scene.lightingEnvironment.intensity = CGFloat(BackdropIBL.intensity)
        // The preview shows the same environment — the backdrop is
        // lighting, so the die in the editor must answer to it too.
        previewScene.background.contents = image ?? UIColor.black
        previewScene.lightingEnvironment.contents = image
        previewScene.lightingEnvironment.intensity = CGFloat(BackdropIBL.intensity)
    }

    /// Environment-light tuning for the backdrop channel. A plain photo is
    /// LDR, so modest intensity — the analytic lights still carry the mood.
    private enum BackdropIBL {
        static let intensity: Double = 1.0
    }

    /// One mood per preset — the SceneKit mapping is omni intensity,
    /// shadow softness/darkness, and ambient fill level. Applies to any
    /// root node holding named lights, so the preview honors the picker.
    private func applyLighting(_ preset: LightingPreset, in rootNode: SCNNode) {
        let key = rootNode.childNode(withName: NodeName.keyLight, recursively: false)?.light
        let fill = rootNode.childNode(withName: NodeName.fillLight, recursively: false)?.light
        switch preset {
        case .studio:
            key?.intensity = 1000
            key?.shadowRadius = 6
            key?.shadowColor = UIColor.black.withAlphaComponent(0.5)
            fill?.color = UIColor(white: 0.35, alpha: 1)
        case .soft:
            key?.intensity = 700
            key?.shadowRadius = 14
            key?.shadowColor = UIColor.black.withAlphaComponent(0.3)
            fill?.color = UIColor(white: 0.5, alpha: 1)
        case .dramatic:
            key?.intensity = 1400
            key?.shadowRadius = 2
            key?.shadowColor = UIColor.black.withAlphaComponent(0.75)
            fill?.color = UIColor(white: 0.15, alpha: 1)
        }
    }

    /// The preview world's staging — die-scale, so `Bounds` doesn't apply.
    /// The camera replicates RealityKit's preview framing: the same 40°
    /// vertical field of view and view elevation, at a distance that puts
    /// the 3-unit die at the RealityKit die's angular size (a 0.03 m die
    /// seen from ~0.097 m). SceneKit's die is 100× the meter scale, so the
    /// same angle lands ~9.7 units out — `(0, 5.5, 8)` keeps the 34.5°
    /// elevation and doubles as the distance match.
    private enum Preview {
        static let cameraFieldOfView: CGFloat = 40
        static let cameraPosition = SCNVector3(x: 0, y: 5.5, z: 8)
        static let keyPosition = SCNVector3(x: 0, y: 6, z: 4)
        static let fillWhiteness: CGFloat = 0.4
        /// A dark ground slab under the die — a floating die can't be
        /// judged. It sits *below* the spinning die's lowest reach (the
        /// 3-unit cube's vertex radius ≈ 2.6 about its center), so the
        /// tumble never clips the surface; the die hovers just above it
        /// and its shadow does the grounding. Finite in depth so the far
        /// edge makes a horizon — the backdrop stays visible above it
        /// (it's an editable setting the preview must still show).
        static let floorTopY: Float = -2.7
        static let floorWidth: CGFloat = 80
        static let floorDepth: CGFloat = 20
        static let floorCenterZ: Float = 6
        static let floorColor = UIColor(white: 0.12, alpha: 1)
        static let spinX: CGFloat = 0.9
        static let spinY: CGFloat = 1.6
        static let spinDuration: TimeInterval = 3
    }

    /// The appearance editor's live preview: one die, a camera, lights —
    /// and nothing else. Reuses `makeDie` minus its physics (a statue has
    /// no table to hit). The die spins on a mixed axis so every face reads.
    /// Lights carry the table's names so `applyLighting` reaches them.
    private func setUpPreview() {
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = Preview.cameraFieldOfView
        camera.position = Preview.cameraPosition
        previewScene.rootNode.addChildNode(camera)
        // `look(at:)` alone leaves this oblique downward view vertically
        // inverted — the floor lands above the die. The flipped `up` keeps
        // world-up on screen so the ground reads below the die, matching
        // RealityKit's preview (which needs the same correction).
        camera.look(at: SCNVector3Zero, up: SCNVector3(0, -1, 0),
                    localFront: SCNVector3(0, 0, -1))

        let die = Self.makeDie(at: SCNVector3Zero, shape: dieShape,
                               appearance: theme.appearance.die.effective)
        die.physicsBody = nil
        die.runAction(SCNAction.repeatForever(
            SCNAction.rotateBy(x: Preview.spinX, y: Preview.spinY, z: 0,
                               duration: Preview.spinDuration)))
        previewScene.rootNode.addChildNode(die)
        previewDie = die

        // Ground slab under the die — its top face sits just below the
        // spinning die's lowest reach, leaving room for the tumble.
        let floorMaterial = SCNMaterial()
        floorMaterial.diffuse.contents = Preview.floorColor
        floorMaterial.specular.contents = UIColor.black
        let floor = SCNNode(geometry: SCNBox(
            width: Preview.floorWidth, height: 0.2, length: Preview.floorDepth,
            chamferRadius: 0))
        floor.geometry?.materials = [floorMaterial]
        floor.position = SCNVector3(x: 0, y: Preview.floorTopY - 0.1,
                                    z: Preview.floorCenterZ)
        previewScene.rootNode.addChildNode(floor)

        let key = SCNNode()
        key.name = NodeName.keyLight
        key.light = SCNLight()
        key.light?.type = .omni
        // The preview key casts like the table's — `castsShadow` defaults
        // false, so the die's shadow only lands once it's asked for.
        key.light?.castsShadow = true
        key.position = Preview.keyPosition
        previewScene.rootNode.addChildNode(key)
        let fill = SCNNode()
        fill.name = NodeName.fillLight
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.color = UIColor(white: Preview.fillWhiteness, alpha: 1)
        previewScene.rootNode.addChildNode(fill)
    }

    /// The geometry a die of `shape` takes — chamfered box or generated
    /// icosahedron — already materialized: materials live on the geometry,
    /// so a preview-die swap gets the skin on the way in. Internal so
    /// `respawnDice` can rebuild the preview in a new shape.
    static func dieGeometry(for shape: DieShape,
                            appearance: DieAppearance) -> SCNGeometry {
        let geometry: SCNGeometry
        switch shape {
        case .d6:
            // Chamfered box: the rounded edge is what lets a die tumble
            // instead of sliding like a brick.
            geometry = SCNBox(width: 3, height: 3, length: 3, chamferRadius: 0.1)
        case .d20:
            geometry = DieGeometry.icosahedron(radius: Bounds.d20Radius)
        }
        // Face textures map to material slots by inspecting the geometry's
        // own vertex data — never a hardcoded index order (see
        // DieFaceTexture).
        geometry.materials = DieFaceTexture.materials(
            for: geometry, shape: shape, appearance: appearance)
        return geometry
    }

    private static func makeDie(at position: SCNVector3, shape: DieShape,
                                appearance: DieAppearance) -> SCNNode {
        let geometry = dieGeometry(for: shape, appearance: appearance)
        let die = SCNNode(geometry: geometry)
        die.position = position
        die.castsShadow = true

        // `shape: nil` derives the collider from the node's geometry —
        // for the box primitive SceneKit documents an idealized box,
        // for a custom mesh the derived type isn't specified, so the
        // d20 asks for its convex hull explicitly.
        let physicsShape = shape == .d20
            ? SCNPhysicsShape(geometry: geometry,
                              options: [.type: SCNPhysicsShape.ShapeType.convexHull])
            : nil
        let body = SCNPhysicsBody(type: .dynamic, shape: physicsShape)
        let diceAndTable = PhysicsCategory.die.union(.table).rawValue
        body.categoryBitMask = PhysicsCategory.die.rawValue
        body.collisionBitMask = diceAndTable
        // M4 reads contacts for haptics/audio; the dice opt in, the table's
        // `contactTestBitMask` stays 0 — one side opting in is enough.
        body.contactTestBitMask = diceAndTable
        die.physicsBody = body

        return die
    }
}

/// Builds the d20's flat-shaded mesh from `Icosahedron`'s model data:
/// every face owns its three vertices (shared vertices would blend
/// normals across the ridge), and each face is its own
/// `SCNGeometryElement` so `materials` gets twenty slots the way the
/// box's element-groups give six. Top-level and non-isolated so tests
/// can build the same geometry the table spawns.
enum DieGeometry {
    static func icosahedron(radius: Float) -> SCNGeometry {
        var positions: [SCNVector3] = []
        var normals: [SCNVector3] = []
        var uvs: [CGPoint] = []
        positions.reserveCapacity(60)
        normals.reserveCapacity(60)
        uvs.reserveCapacity(60)
        for (index, face) in Icosahedron.faces.enumerated() {
            let normal = Icosahedron.normals[index]
            for (vertex, uv) in zip(
                [face.x, face.y, face.z].map { Icosahedron.vertices[$0] },
                DieFaceTexture.triangleUVs) {
                positions.append(SCNVector3(vertex * radius))
                normals.append(SCNVector3(normal))
                // SceneKit samples v down like UIKit draws — the shared
                // image-space template applies unflipped.
                uvs.append(CGPoint(x: CGFloat(uv.x), y: CGFloat(uv.y)))
            }
        }
        // Int32, not Int: SceneKit stores [Int] indices at 8 bytes each,
        // and Metal has no 64-bit index buffers — the element silently
        // renders nothing (measured: dice invisible, physics intact).
        let elements = Icosahedron.faces.indices.map {
            SCNGeometryElement(indices: [Int32(3 * $0), Int32(3 * $0 + 1),
                                         Int32(3 * $0 + 2)],
                               primitiveType: .triangles)
        }
        return SCNGeometry(sources: [
            SCNGeometrySource(vertices: positions),
            SCNGeometrySource(normals: normals),
            SCNGeometrySource(textureCoordinates: uvs),
        ], elements: elements)
    }
}

extension SCNPhysicsBody {
    /// Immovable table geometry: reports its category, collides with dice,
    /// reports no contacts itself — the dice opt in, the table doesn't have to.
    /// (Contact delivery is asymmetric: one side's `contactTestBitMask`
    /// matching the other's category is enough.)
    /// `shape` defaults to nil — derive the collider from the node's own
    /// geometry. The floor overrides it because its geometry is the
    /// oversized visual felt, not the play volume.
    static func tableBody(shape: SCNPhysicsShape? = nil) -> SCNPhysicsBody {
        let body = SCNPhysicsBody(type: .static, shape: shape)
        body.categoryBitMask = PhysicsCategory.table.rawValue
        body.collisionBitMask = PhysicsCategory.die.rawValue
        return body
    }
}
