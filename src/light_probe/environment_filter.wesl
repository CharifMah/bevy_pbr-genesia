import bevy_render::maths::PI;
import package::render::{
    pbr_lighting as lighting,
    utils::{sample_cosine_hemisphere, dir_to_cube_uv, sample_cube_dir, hammersley_2d, rand_vec2f}
};

struct FilteringConstants {
    mip_level: f32,
    sample_count: u32,
    roughness: f32,
    noise_size_bits: vec2u,
}

@group(0) @binding(0) var input_texture: texture_2d_array<f32>;
@group(0) @binding(1) var input_sampler: sampler;
@group(0) @binding(2) var output_texture: texture_storage_2d_array<rgba16float, write>;
@group(0) @binding(3) var<uniform> constants: FilteringConstants;
@group(0) @binding(4) var blue_noise_texture: texture_2d_array<f32>;

/// Sample an environment map with a specific LOD
fn sample_environment(dir: vec3f, level: f32) -> vec4f {
    let cube_uv = dir_to_cube_uv(dir);
    return textureSampleLevel(input_texture, input_sampler, cube_uv.uv, cube_uv.face, level);
}

/// Blue noise randomization
@if(HAS_BLUE_NOISE)
fn sample_noise(pixel_coords: vec2u) -> vec4f {
    let noise_size = vec2u(1) << constants.noise_size_bits;
    let noise_size_mask = noise_size - vec2u(1u);
    let noise_coords = pixel_coords & noise_size_mask;
    let uv = vec2f(noise_coords) / vec2f(noise_size);
    return textureSampleLevel(blue_noise_texture, input_sampler, uv, 0u, 0.0);
}
@else
/// pseudo-random numbers using RNG
fn sample_noise(pixel_coords: vec2u) -> vec4f {
    var rng_state: u32 = (pixel_coords.x * 3966231743u) ^ (pixel_coords.y * 3928936651u);
    let rnd = rand_vec2f(&rng_state);
    return vec4f(rnd, 0.0, 0.0);
}

/// Calculate LOD for environment map lookup using filtered importance sampling
fn calculate_environment_map_lod(pdf: f32, width: f32, samples: f32) -> f32 {
    // Solid angle of current sample
    let omega_s = 1.0 / (samples * pdf);

    // Solid angle of a texel in the environment map
    let omega_p = 4.0 * PI / (6.0 * width * width);

    // Filtered importance sampling: compute the correct LOD
    return 0.5 * log2(omega_s / omega_p);
}

const VOIES: u32 = 64u;
const COTE_DE_TUILE: u32 = constants::MIRROR_TILE_SIZE;

var<workgroup> partielles: array<vec4f, VOIES>;

fn tours(echantillons: u32) -> u32 {
    return (echantillons + VOIES - 1u) / VOIES;
}

fn reduire(voie: u32, valeur: vec4f) -> vec4f {
    partielles[voie] = valeur;
    workgroupBarrier();
    for (var ecart = VOIES / 2u; ecart > 0u; ecart = ecart / 2u) {
        if (voie < ecart) {
            partielles[voie] = partielles[voie] + partielles[voie + ecart];
        }
        workgroupBarrier();
    }
    return partielles[0];
}

fn copier_le_miroir(groupe: vec3u, voie: u32) {
    let size = textureDimensions(output_texture).xy;
    let coords = groupe.xy * COTE_DE_TUILE + vec2u(voie % COTE_DE_TUILE, voie / COTE_DE_TUILE);
    if (any(coords >= size)) {
        return;
    }
    let uv = (vec2f(coords) + 0.5) / vec2f(size);
    let normal = sample_cube_dir(uv, groupe.z);
    textureStore(output_texture, coords, groupe.z, vec4f(sample_environment(normal, 0.0).rgb, 1.0));
}

fn echantillon_de_radiance(i: u32, normal: vec3f, roughness: f32, bruit: vec2f, source_width: f32) -> vec4f {
    let sample_count = constants.sample_count;
    let xi = fract(hammersley_2d(i, sample_count) + bruit);
    let light_dir = lighting::sample_visible_ggx(xi, roughness, normal, normal);
    let NdotL = dot(normal, light_dir);
    if (NdotL <= 0.0) {
        return vec4f(0.0);
    }
    let NdotH = dot(normal, normalize(normal + light_dir));
    let G = lighting::G_Smith(dot(normal, normal), NdotL, roughness);
    let pdf = lighting::ggx_vndf_pdf(normal, NdotH, roughness);
    let lod = calculate_environment_map_lod(pdf, source_width, f32(sample_count));
    return vec4f(sample_environment(light_dir, max(0.0, lod)).rgb, 1.0) * (NdotL * G);
}

const COSINUS_MIN_D_IRRADIANCE: f32 = 0.001;

fn echantillon_d_irradiance(i: u32, coords: vec2u, face: u32, normal: vec3f, source_width: f32) -> vec4f {
    var rng: u32 = (coords.x * 2131358057u) ^ (coords.y * 3416869721u) ^ (face * 1199786941u) ^ (i * 566200673u);
    let sample_dir = sample_cosine_hemisphere(normal, &rng);
    let pdf = max(dot(normal, sample_dir), COSINUS_MIN_D_IRRADIANCE) / PI;
    let lod = calculate_environment_map_lod(pdf, source_width, f32(constants.sample_count));
    return vec4f(sample_environment(sample_dir, max(0.0, lod)).rgb, 0.0);
}

@compute
@workgroup_size(64, 1, 1)
fn generate_radiance_map(@builtin(workgroup_id) groupe: vec3u, @builtin(local_invocation_index) voie: u32) {
    if (constants.mip_level == 0.0) {
        copier_le_miroir(groupe, voie);
        return;
    }
    let size = textureDimensions(output_texture).xy;
    let source_width = f32(textureDimensions(input_texture, 0).x);
    let coords = groupe.xy;
    let normal = sample_cube_dir((vec2f(coords) + 0.5) / vec2f(size), groupe.z);
    let roughness = lighting::perceptualRoughnessToRoughness(constants.roughness);
    let bruit = sample_noise(coords).rg;
    var cumul = vec4f(0.0);
    for (var tour = 0u; tour < tours(constants.sample_count); tour++) {
        let i = tour * VOIES + voie;
        if (i < constants.sample_count) {
            cumul += echantillon_de_radiance(i, normal, roughness, bruit, source_width);
        }
    }
    let total = reduire(voie, cumul);
    if (voie == 0u) {
        let radiance = select(total.rgb, total.rgb / total.w, total.w > 0.0);
        textureStore(output_texture, coords, groupe.z, vec4f(radiance, 1.0));
    }
}

@compute
@workgroup_size(64, 1, 1)
fn generate_irradiance_map(@builtin(workgroup_id) groupe: vec3u, @builtin(local_invocation_index) voie: u32) {
    let size = textureDimensions(output_texture).xy;
    let coords = groupe.xy;
    let normal = sample_cube_dir((vec2f(coords) + 0.5) / vec2f(size), groupe.z);
    let source_width = f32(textureDimensions(input_texture, 0).x);
    var cumul = vec4f(0.0);
    for (var tour = 0u; tour < tours(constants.sample_count); tour++) {
        let i = tour * VOIES + voie;
        if (i < constants.sample_count) {
            cumul += echantillon_d_irradiance(i, coords, groupe.z, normal, source_width);
        }
    }
    let total = reduire(voie, cumul);
    if (voie == 0u) {
        textureStore(output_texture, coords, groupe.z, vec4f(total.rgb / f32(constants.sample_count), 1.0));
    }
}
