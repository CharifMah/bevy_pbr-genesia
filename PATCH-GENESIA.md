# Genesia patch of bevy_pbr

Origin: bevy_pbr 0.20.1 from crates.io (MIT OR Apache-2.0), copied unchanged,
then patched. The root `Cargo.toml` redirects it with
`[patch.crates-io] bevy_pbr = { path = "vendor/bevy_pbr" }`.

Line numbers below are those of the patched tree; `git show` of the second
commit is the authoritative diff.

## Atmosphere bind groups rebuilt only on a key

- `src/atmosphere/resources.rs:605-612`: `AtmosphereBindGroupsKey` holds the ids
  of the five uniform buffers, the seven texture views and the two samplers the
  bind groups reference, plus the view's `Msaa`, which sets the sample count of
  their layouts.
- `src/atmosphere/resources.rs:603`: `AtmosphereBindGroups` carries that key.
- `src/atmosphere/resources.rs:638`: the query reads the component as
  `Option<&AtmosphereBindGroups>`.
- `src/atmosphere/resources.rs:688-696`: the five buffer ids and the two sampler
  ids are read once per run, before the view loop.
- `src/atmosphere/resources.rs:710-725`: each view builds its key and `continue`s
  before the five `create_bind_group` calls when the cached key matches.
- `src/atmosphere/resources.rs:843`: the new bind groups are stored with their key.

Why: the system rebuilt five bind groups for every atmosphere camera on every
frame, at 150 µs median, 515 µs mean and 8.7 ms P99 on the compute pool in Tracy,
because `create_bind_group` competes with other render systems inside wgpu, and
Genesia runs a second atmosphere camera for the scope. Dynamic uniform buffers
keep their id unless they grow and the texture cache hands back the same views,
so a steady frame matches; the dynamic offsets are still passed at draw time, so
a cached bind group stays correct.

## Transmittance and multiscattering LUTs baked once per parameter set

- `src/atmosphere/mod.rs:163`: `FixedLutsCache` is initialised in the render app.
- `src/atmosphere/node.rs:27-51`: the cache is a `VecDeque` of at most 32 entries,
  each holding the two LUT `TextureViewId`s and a parameter hash; `Noter` drops an
  entry sharing a texture with the newcomer, evicts the oldest when full, then
  appends.
- `src/atmosphere/node.rs:53-73`: `fixed_luts_key` folds, with a FNV-style `fold`,
  the ground albedo, the inner and outer radius, the `world_to_atmosphere` matrix
  and the two LUT sizes, which is every input of both bakes, into a `u64`.
- `src/atmosphere/node.rs:137-144`: the entry is built from `AtmosphereTextures`
  and `ExtractedAtmosphere`, and membership sets `lFixesCuites`.
- `src/atmosphere/node.rs:148-182`: the transmittance and multiscattering
  dispatches run only when `lFixesCuites` is false, and the entry is recorded just
  after them.

Why: both LUTs describe the atmosphere, not the camera, yet they were dispatched
on every frame for every atmosphere view; when both cameras ask for the same LUT
sizes the texture cache gives them the same views, so the entry written for the
first camera also skips the second camera's bakes. A new planet radius, ground
albedo, transform or LUT size changes the key and re-bakes in place.

## An inactive camera is skipped, not panicked on

- `src/atmosphere/resources.rs:640-645`: the bind-group query also requires
  `ExtractedView` and `AtmosphereTransformsOffset`.

Why: `extract_cameras` strips `ExtractedView` from an inactive camera, so
`prepare_atmosphere_transforms` writes no `AtmosphereTransforms` uniform for it,
while `prepare_atmosphere_bind_groups` still matched the entity, found no buffer
and failed with `AtmosphereTransforms uniform buffer missing`; Genesia hit it
when the atmosphere entity spawned behind the loading veil. An inactive camera
gets its bind groups the frame it becomes active, and skipping it changes nothing
visible because that camera renders no view.

## Probe bind groups wait for their uniforms

- `src/atmosphere/environment.rs:117-132`: the five `.unwrap()` calls on the
  atmosphere, settings, transforms, view and lights bindings become one
  `let (…) else { continue }`; `:138-142` hands the unwrapped bindings to the
  entries.

Why: a probe whose uniforms were not written yet aborted the render thread;
skipping it leaves the probe without `AtmosphereProbeBindGroups` for one frame,
and the environment pass (`environment.rs:329`) simply does not draw it until the
next run creates the bind group.

## Sky transmittance integrated on flat segments

- `src/atmosphere/render_sky.wesl:33-35`: `FLAT_SEGMENT_ALTITUDE_SPAN = 0.02`,
  `FLAT_SEGMENT_SLOPE = 0.1` and `FLAT_SEGMENT_STEPS = 2`.
- `src/atmosphere/render_sky.wesl:37-46`: `segment_transmittance` sums the
  absorption and scattering density at two midpoints and returns
  `exp(-extinction * step_length)` when the segment rises by less than 2 % of the
  atmosphere thickness or a tenth of its length, and calls
  `sample_transmittance_lut_segment` otherwise.
- `src/atmosphere/render_sky.wesl:84`: the transmittance to the geometry goes
  through it instead of the raw LUT segment sample.

Why: `render_sky` took that transmittance as a ratio of two LUT samples, and the
LUT stores the transmittance to the top of the atmosphere, close to zero along
grazing rays with Genesia's aerosols, so the ratio turned into per-channel noise:
rows of magenta, teal and yellow dashes across the geometry near the ground, a
greenish line on the horizon from altitude. Steeper segments keep the LUT path,
where the ratio is well conditioned and two samples would be too few.

## Environment filtering: one workgroup of 64 lanes per texel

- `src/light_probe/environment_filter.wesl:55-58`: `VOIES = 64`, `COTE_DE_TUILE`
  aliased to the `MIRROR_TILE_SIZE` shader constant, and the `partielles` workgroup
  array.
- `src/light_probe/environment_filter.wesl:60-62`: `tours` gives the number of
  sample rounds a lane runs.
- `src/light_probe/environment_filter.wesl:64-74`: `reduire` stores the lane's
  accumulator and sums the 64 values with a barrier between halvings.
- `src/light_probe/environment_filter.wesl:76-85`: `copier_le_miroir` copies one
  texel of the mirror mip from the source cube, one `MIRROR_TILE_SIZE` square per
  workgroup and one texel per lane.
- `src/light_probe/environment_filter.wesl:87-100`: `echantillon_de_radiance` is
  the old loop body — GGX VNDF sample from a Hammersley point rotated by blue
  noise, Smith term, GGX pdf, mip from `calculate_environment_map_lod`.
- `src/light_probe/environment_filter.wesl:102-111`: `echantillon_d_irradiance`
  keeps the per-texel and per-sample RNG seed and the cosine-hemisphere sample,
  and takes its mip from `calculate_environment_map_lod` on the cosine pdf,
  floored by `COSINUS_MIN_D_IRRADIANCE`, where the old code read mip 0.
- `src/light_probe/environment_filter.wesl:113-137`: `generate_radiance_map`
  becomes one workgroup of 64 lanes per texel: mip 0 takes the mirror copy, the
  others accumulate `sample_count` samples spread over the lanes, reduce, and lane
  0 writes the weight-normalised colour.
- `src/light_probe/environment_filter.wesl:139-157`: `generate_irradiance_map`
  uses the same layout and lane 0 divides the reduced sum by `sample_count`.
- `src/light_probe/generate.rs:70` and `:272-279`: `MIRROR_TILE_SIZE = 8` reaches
  the shader as `ShaderDefVal::UInt`, next to the unchanged `HAS_BLUE_NOISE` flag
  now pushed into the same vector.
- `src/light_probe/generate.rs:656`: the irradiance sample count drops from 1024
  to 64.
- `src/light_probe/generate.rs:890-898`: radiance dispatches one workgroup per
  texel for the filtered mips and one per mirror tile at mip 0, with `max(1)` so a
  mip below one texel still runs.
- `src/light_probe/generate.rs:919-920`: the irradiance dispatch is sized from the
  diffuse map instead of the hardcoded `4, 4`.

Why: 8x8 threads gave one thread per texel and `generate_irradiance_map` took 1024
cosine samples per texel at the finest mip — about six million reads and 3.5 ms on
an RTX 2060, in every view. Sixty-four samples per texel spread over 64 lanes make
the pass latency-bound instead of arithmetic-bound, and irradiance now reads the
mip its cosine pdf implies instead of mip 0, so those samples integrate a blurred
source. The mirror mip is a copy, so it no longer runs the GGX loop at all.

## Manifest

- `Cargo.toml:274`: adds `non_snake_case = "allow"` under `[lints.rust]`; no other
  manifest line changes.

Why: the naming convention this patch follows — PascalCase functions, `pParam`,
`lVariable`, `_Champ` — is the workspace's, and rustc's `non_snake_case` has no
inverse lint to disable it per item.

## Fork

Published as <https://github.com/CharifMah/bevy_pbr-genesia> (public, MIT OR
Apache-2.0 as upstream, licence files kept). Commit 1 is bevy_pbr 0.20.1 exactly as
crates.io ships it, commit 2 is this patch, so `git log -p` shows the Genesia change
alone.

## Updating

When moving to a new bevy_pbr version, check first whether upstream caches
these bind groups itself. If not, copy the new version and reapply the edit
above (search for `AtmosphereBindGroupsKey`). Reapply the irradiance sampling unless upstream filters it itself. If a new resource is bound in
these bind groups, add its id to the key. Reapply `segment_transmittance` unless
upstream no longer divides LUT samples for the transmittance to geometry.
Reapply the `ExtractedView` and `AtmosphereTransformsOffset` filter unless
`prepare_atmosphere_bind_groups` gates on a written transform uniform itself.
Reapply `FixedLutsCache` unless upstream stops re-baking the transmittance and
multiscattering LUTs on every frame, and keep the probe binding guard in
`environment.rs` unless upstream stops unwrapping those bindings.
The filter rewrite is the largest piece: it changes the pipeline's workgroup size
and gives one workgroup per texel, so it must be replayed with `generate.rs` — the
`MIRROR_TILE_SIZE` shader def and the two dispatch sites — not as a shader-only
change.

To move the fork itself: unpack the new `.crate` from crates.io on a scratch branch,
commit it as `upstream: bevy_pbr <version>`, replace the tree with the new vendored
copy (`rsync -a --delete --exclude=.git vendor/bevy_pbr/ <fork>/`) and commit the
replayed patch. `diff -ru --exclude=.git <fork> vendor/bevy_pbr` must come back empty
before pushing.
