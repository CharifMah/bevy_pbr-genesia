# Genesia patch of bevy_pbr

Origin: bevy_pbr 0.20.1 from crates.io (MIT OR Apache-2.0), copied unchanged,
then patched. The root `Cargo.toml` redirects it with
`[patch.crates-io] bevy_pbr = { path = "vendor/bevy_pbr" }`.

## Why

`prepare_atmosphere_bind_groups` rebuilt the five atmosphere bind groups
(transmittance, multiscattering, sky view, aerial view, render sky) for every
atmosphere camera on every frame, even when none of their inputs had changed.
Tracy showed a 150 µs median, a 515 µs mean and an 8.7 ms P99 on the compute
pool, because `create_bind_group` competes with other render systems inside
wgpu. Genesia has two atmosphere cameras when the scope is open (player and
scope), which doubles the cost. The system is private, so the game cannot
replace it from outside.

## What

- `src/atmosphere/resources.rs`: `AtmosphereBindGroups` stores an
  `AtmosphereBindGroupsKey` made of the ids of every resource the bind groups
  reference: the five uniform buffers, the four LUT views, the depth view, the
  two scattering medium LUT views, the two samplers, and the view's `Msaa`.
  `prepare_atmosphere_bind_groups` rebuilds a view's bind groups only when its
  key differs from the stored one. Dynamic uniform buffers keep their id unless
  they grow, and the texture cache hands back the same textures, so in a steady
  frame the key matches and nothing is created. The dynamic offsets are still
  passed at draw time, so cached bind groups stay correct.
- Unchanged: public API, layouts, every other system.

## Atmosphere on an inactive camera

`extract_cameras` strips `ExtractedView` from a camera whose `Camera.is_active`
is false, but `extract_atmosphere` and `prepare_atmosphere_textures` still give
that camera `ExtractedAtmosphere`, its settings and its LUT textures, and the
`ViewDepthStencilTexture` of its last active frame stays on the render entity.
`prepare_atmosphere_transforms` needs `ExtractedView` to write the
`AtmosphereTransforms` uniform, so it writes nothing for such a camera, while
`prepare_atmosphere_bind_groups` did not need it: it matched the inactive
camera, found no `AtmosphereTransforms` buffer and panicked with
`Failed to prepare atmosphere bind groups. AtmosphereTransforms uniform buffer
missing`. Genesia hit it when the atmosphere entity spawned while the player
camera was still inactive behind the loading veil.

- `src/atmosphere/resources.rs`: `prepare_atmosphere_bind_groups` now requires
  `ExtractedView` and `AtmosphereTransformsOffset`, exactly the views whose
  transform uniform was written this frame. An inactive camera gets its bind
  groups the frame it becomes active; skipping it meanwhile changes nothing
  visible, that camera renders no view.

## Coloured lines near the horizon

`render_sky` took the transmittance to a surface as the ratio of two
transmittance LUT samples. The LUT stores the transmittance to the top of the
atmosphere, which is close to zero along grazing rays with Genesia's aerosols,
so the ratio turned into per-channel noise: rows of magenta, teal and yellow
dashes across the geometry near the ground, a greenish line on the horizon from
altitude.

- `src/atmosphere/render_sky.wesl`: `segment_transmittance` integrates the
  medium density over two midpoint samples when the segment is flat: its
  altitude changes by less than 2 % of the atmosphere thickness, or by less than
  a tenth of its length. Steeper segments keep
  `sample_transmittance_lut_segment`, where the ratio is well conditioned and
  two samples would be too few.

## Irradiance of the sky environment map

The atmosphere environment map is filtered every frame. The irradiance pass took
1024 cosine samples per texel at the finest mip (32 x 32 x 6 texels, about six
million reads): 3.5 ms on an RTX 2060, in every view.

- `src/light_probe/environment_filter.wesl`: `echantillon_d_irradiance` reads
  the mip given by filtered importance sampling
  (`calculate_environment_map_lod`, cosine pdf), as the radiance pass does.
- `src/light_probe/generate.rs`: 64 samples instead of 1024.

## Fork

Published as <https://github.com/CharifMah/bevy_pbr-genesia> (public, MIT OR
Apache-2.0 as upstream, licence files kept). Commit 1 is bevy_pbr 0.20.1 exactly as
crates.io ships it, commit 2 is this patch, so `git log -p` shows the Genesia change
alone. The vendored copy also carries the workspace lint allowance in `Cargo.toml`
(`non_snake_case = "allow"`), which lands in that same commit.

## Updating

When moving to a new bevy_pbr version, check first whether upstream caches
these bind groups itself. If not, copy the new version and reapply the edit
above (search for `AtmosphereBindGroupsKey`). Reapply the irradiance sampling unless upstream filters it itself. If a new resource is bound in
these bind groups, add its id to the key. Reapply `segment_transmittance` unless
upstream no longer divides LUT samples for the transmittance to geometry.
Reapply the `ExtractedView` and `AtmosphereTransformsOffset` filter unless
`prepare_atmosphere_bind_groups` gates on a written transform uniform itself.

To move the fork itself: unpack the new `.crate` from crates.io on a scratch branch,
commit it as `upstream: bevy_pbr <version>`, replace the tree with the new vendored
copy (`rsync -a --delete --exclude=.git vendor/bevy_pbr/ <fork>/`) and commit the
replayed patch. `diff -ru --exclude=.git <fork> vendor/bevy_pbr` must come back empty
before pushing.
