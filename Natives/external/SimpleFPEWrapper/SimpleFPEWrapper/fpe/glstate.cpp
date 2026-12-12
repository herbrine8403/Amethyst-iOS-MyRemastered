// SimpleFPEWrapper - SimpleFPEWrapper/fpe/glstate.cpp
// Copyright (c) 2026 MobileGL-Dev
// Licensed under the GNU Lesser General Public License v3.0:
//   https://www.gnu.org/licenses/gpl-3.0.txt
//   https://www.gnu.org/licenses/lgpl-3.0.txt
// SPDX-License-Identifier: LGPL-3.0-only
// End of Source File Header

#include <cmath>
#include "types.h"
#include "transformation.h"
#include "fpe_shadergen.h"
#include "../init.h"
#include "../perf_counters.h"
#include <cstddef>
#include <cstring>
#include <string>
#include <unordered_map>
#include <format>
#include <glm/gtc/matrix_inverse.hpp>

#define DEBUG 0

namespace {
// Every uniform name a generated program can declare, mapped to the slot in
// program_uniform_locations_t that holds its location. Built once: the
// names are fixed by the generator, not by any program.
using uniform_slot_table_t = std::unordered_map<std::string, size_t>;
const uniform_slot_table_t& uniformSlots() {
    static const uniform_slot_table_t table = [] {
        uniform_slot_table_t slots;
        const auto add = [&slots](std::string name, size_t offset) {
            slots.emplace(std::move(name), offset);
        };
        const auto each = [&add](size_t base, int count, const char* format) {
            for (int i = 0; i < count; ++i)
                add(std::vformat(format, std::make_format_args(i)), base + i * sizeof(GLint));
        };
#define SFPEW_UNIFORM_SLOT(field) offsetof(program_uniform_locations_t, field)
        add("ModelViewMat", SFPEW_UNIFORM_SLOT(model_view));
        add("ModelViewProjMat", SFPEW_UNIFORM_SLOT(model_view_projection));
        add("NormalMat", SFPEW_UNIFORM_SLOT(normal));
        add("LightModelAmbient", SFPEW_UNIFORM_SLOT(light_model_ambient));
        add("FrontMaterialAmbient", SFPEW_UNIFORM_SLOT(front_material_ambient));
        add("FrontMaterialDiffuse", SFPEW_UNIFORM_SLOT(front_material_diffuse));
        add("FrontMaterialEmission", SFPEW_UNIFORM_SLOT(front_material_emission));
        add("FrontMaterialSpecular", SFPEW_UNIFORM_SLOT(front_material_specular));
        add("FrontMaterialShininess", SFPEW_UNIFORM_SLOT(front_material_shininess));
        add("BackMaterialAmbient", SFPEW_UNIFORM_SLOT(back_material_ambient));
        add("BackMaterialDiffuse", SFPEW_UNIFORM_SLOT(back_material_diffuse));
        add("BackMaterialEmission", SFPEW_UNIFORM_SLOT(back_material_emission));
        add("BackMaterialSpecular", SFPEW_UNIFORM_SLOT(back_material_specular));
        add("BackMaterialShininess", SFPEW_UNIFORM_SLOT(back_material_shininess));
        add("FogColor", SFPEW_UNIFORM_SLOT(fog_color));
        add("FogDensity", SFPEW_UNIFORM_SLOT(fog_density));
        add("FogStart", SFPEW_UNIFORM_SLOT(fog_start));
        add("FogEnd", SFPEW_UNIFORM_SLOT(fog_end));
        add("alpharef", SFPEW_UNIFORM_SLOT(alpha_ref));
        add("alphafunc", SFPEW_UNIFORM_SLOT(alpha_func));
        add("PointSize", SFPEW_UNIFORM_SLOT(point_size));
        add("PointSizeMin", SFPEW_UNIFORM_SLOT(point_size_min));
        add("PointSizeMax", SFPEW_UNIFORM_SLOT(point_size_max));
        add("PointDistanceAttenuation", SFPEW_UNIFORM_SLOT(point_distance_attenuation));
        add("PointFadeThreshold", SFPEW_UNIFORM_SLOT(point_fade_threshold));
        add("IsPointPrimitive", SFPEW_UNIFORM_SLOT(is_point_primitive));
        add("PointSpriteLowerLeftOrigin", SFPEW_UNIFORM_SLOT(point_sprite_lower_left_origin));
        add("PolygonStipple", SFPEW_UNIFORM_SLOT(polygon_stipple_rows));
        each(SFPEW_UNIFORM_SLOT(clip_planes), 6, "ClipPlane{}");
        each(SFPEW_UNIFORM_SLOT(light_ambient), MAX_LIGHTS, "Light{}Ambient");
        each(SFPEW_UNIFORM_SLOT(light_diffuse), MAX_LIGHTS, "Light{}Diffuse");
        each(SFPEW_UNIFORM_SLOT(light_specular), MAX_LIGHTS, "Light{}Specular");
        each(SFPEW_UNIFORM_SLOT(light_position), MAX_LIGHTS, "Light{}Position");
        each(SFPEW_UNIFORM_SLOT(light_attenuation), MAX_LIGHTS, "Light{}Attenuation");
        each(SFPEW_UNIFORM_SLOT(light_spot_direction), MAX_LIGHTS, "Light{}SpotDirection");
        each(SFPEW_UNIFORM_SLOT(light_spot_params), MAX_LIGHTS, "Light{}SpotParams");
        each(SFPEW_UNIFORM_SLOT(sampler), MAX_TEX, "Sampler{}");
        each(SFPEW_UNIFORM_SLOT(texture_matrix), MAX_TEX, "TexMat{}");
        each(SFPEW_UNIFORM_SLOT(texture_env_color), MAX_TEX, "TexEnvColor{}");
        each(SFPEW_UNIFORM_SLOT(lod_bias), MAX_TEX, "LodBias{}");
        each(SFPEW_UNIFORM_SLOT(texgen_obj_planes), MAX_TEX, "TexGen{}ObjPlanes");
        each(SFPEW_UNIFORM_SLOT(texgen_eye_planes), MAX_TEX, "TexGen{}EyePlanes");
#undef SFPEW_UNIFORM_SLOT
        return slots;
    }();
    return table;
}
} // namespace

void program_uniform_locations_t::initialize(GLuint program) {
    if (initialized || program == 0) return;
    initialized = true;
    SFPEW_PERF_TIME(program_uniform_init);

    // Ask the program what it actually declares, then look up only those.
    // Probing every name the generator could ever emit cost ~190 location
    // queries per new program for the dozen or so a typical one keeps.
    auto* const base = reinterpret_cast<unsigned char*>(this);
    const auto slot = [base](size_t offset) -> GLint& {
        return *reinterpret_cast<GLint*>(base + offset);
    };
    const auto& slots = uniformSlots();
    for (const auto& entry : slots) slot(entry.second) = -1;

    if (g_glFuncs.glGetActiveUniform == nullptr) return;
    GLint count = 0, max_length = 0;
    g_glFuncs.glGetProgramiv(program, GL_ACTIVE_UNIFORMS, &count);
    g_glFuncs.glGetProgramiv(program, GL_ACTIVE_UNIFORM_MAX_LENGTH, &max_length);
    if (count <= 0 || max_length <= 0) return;
    std::string name(static_cast<size_t>(max_length), '\0');
    for (GLint i = 0; i < count; ++i) {
        GLsizei length = 0;
        GLint size = 0;
        GLenum type = 0;
        g_glFuncs.glGetActiveUniform(program, static_cast<GLuint>(i), max_length, &length, &size,
                                     &type, name.data());
        // An array reports its first element; its location is the array's.
        std::string uniform(name.data(), static_cast<size_t>(std::max<GLsizei>(length, 0)));
        if (uniform.ends_with("[0]")) uniform.resize(uniform.size() - 3);
        const auto it = slots.find(uniform);
        if (it == slots.end()) continue;
        slot(it->second) = g_glFuncs.glGetUniformLocation(program, uniform.c_str());
    }
}

void glstate_t::send_uniforms(program_t& program) {
    // LOG()
    const int program_id = program.get_program();
    if (program_id <= 0) return;
    auto& locations = program.uniforms;
    locations.initialize(program_id);
    auto& values = program.uniform_values;
    const bool first_upload = !values.initialized;

    const auto& mv = fpe_uniform.transformation.matrices[matrix_idx(GL_MODELVIEW)];
    const auto& proj = fpe_uniform.transformation.matrices[matrix_idx(GL_PROJECTION)];

    // LOG_D("GL_MODELVIEW: ")
    print_matrix(mv);
    // LOG_D("GL_PROJECTION: ")
    print_matrix(proj);

    const auto differs = [first_upload](const auto& current, const auto& previous) {
        return first_upload || std::memcmp(&current, &previous, sizeof(current)) != 0;
    };
    const bool model_view_changed = differs(mv, values.model_view);
    const bool projection_changed = differs(proj, values.projection);

    if (model_view_changed && locations.model_view >= 0) {
        g_glFuncs.glUniformMatrix4fv(locations.model_view, 1, GL_FALSE,
                                     glm::value_ptr(mv));
    }

    if ((model_view_changed || projection_changed) && locations.model_view_projection >= 0) {
        const auto mat = proj * mv;
        g_glFuncs.glUniformMatrix4fv(locations.model_view_projection, 1, GL_FALSE, glm::value_ptr(mat));
    }
    if (model_view_changed) values.model_view = mv;
    if (projection_changed) values.projection = proj;

    // NormalMat is declared (and consumed) whenever lighting needs it OR
    // texgen_needs_normal() does (defects-plan-2.md 2.6 exposed this: a
    // SPHERE_MAP/NORMAL_MAP/REFLECTION_MAP texgen unit with lighting OFF
    // reads NormalMat too - see add_vs_uniforms's own `!lighting_enable &&
    // texgen_needs_normal(state)` condition), so this upload cannot stay
    // inside the lighting_enable block below: locations.normal was
    // otherwise only ever populated with a value while lighting was on,
    // leaving a texgen-only unit's NormalMat at whatever a fresh uniform
    // defaults to (driver-dependent, typically all-zero) - a degenerate
    // transform for every normal that unit's texgen ever generated from.
    // Harmless no-op when the shader never declared the uniform at all:
    // locations.normal stays -1 from glGetUniformLocation either way.
    if (model_view_changed && locations.normal >= 0) {
        const glm::mat3 normal_matrix = glm::inverseTranspose(glm::mat3(mv));
        g_glFuncs.glUniformMatrix3fv(locations.normal, 1, GL_FALSE, glm::value_ptr(normal_matrix));
    }

    if (fpe_state.fpe_bools.lighting_enable) {
        const auto send_vec4 = [&differs](GLint location, const glm::vec4& value, glm::vec4& previous) {
            if (!differs(value, previous)) return;
            if (location >= 0) g_glFuncs.glUniform4fv(location, 1, glm::value_ptr(value));
            previous = value;
        };

        send_vec4(locations.light_model_ambient, fpe_uniform.light_model_ambient,
                  values.light_model_ambient);

        const auto send_material = [&send_vec4, first_upload](int index, GLint ambient, GLint diffuse,
                                                              GLint emission, GLint specular, GLint shininess,
                                                              const material_t& material,
                                                              program_uniform_values_t& values) {
            send_vec4(ambient, material.ambient, values.material_ambient[index]);
            send_vec4(diffuse, material.diffuse, values.material_diffuse[index]);
            send_vec4(emission, material.emission, values.material_emission[index]);
            send_vec4(specular, material.specular, values.material_specular[index]);
            if ((first_upload || material.shininess != values.material_shininess[index]) && shininess >= 0) {
                g_glFuncs.glUniform1f(shininess, material.shininess);
                values.material_shininess[index] = material.shininess;
            }
        };
        send_material(0, locations.front_material_ambient, locations.front_material_diffuse,
                      locations.front_material_emission, locations.front_material_specular,
                      locations.front_material_shininess, fpe_uniform.materials[0], values);
        if (fpe_state.light_model_two_side) {
            send_material(1, locations.back_material_ambient, locations.back_material_diffuse,
                          locations.back_material_emission, locations.back_material_specular,
                          locations.back_material_shininess, fpe_uniform.materials[1], values);
        }

        for (int i = 0; i < MAX_LIGHTS; ++i) {
            if (!fpe_state.fpe_bools.light_enable[i]) continue;

            const auto& light = fpe_uniform.lights[i];
            send_vec4(locations.light_ambient[i], light.ambient, values.light_ambient[i]);
            send_vec4(locations.light_diffuse[i], light.diffuse, values.light_diffuse[i]);
            send_vec4(locations.light_specular[i], light.specular, values.light_specular[i]);
            send_vec4(locations.light_position[i], light.position, values.light_position[i]);

            const glm::vec4 attenuation(light.constant_attenuation, light.linear_attenuation,
                                        light.quadratic_attenuation, 0.0f);
            if (differs(attenuation, values.light_attenuation[i])) {
                if (locations.light_attenuation[i] >= 0)
                    g_glFuncs.glUniform3fv(locations.light_attenuation[i], 1, glm::value_ptr(attenuation));
                values.light_attenuation[i] = attenuation;
            }
            const glm::vec4 spot_direction(light.spot_direction, 0.0f);
            if (differs(spot_direction, values.light_spot_direction[i])) {
                if (locations.light_spot_direction[i] >= 0)
                    g_glFuncs.glUniform3fv(locations.light_spot_direction[i], 1, glm::value_ptr(spot_direction));
                values.light_spot_direction[i] = spot_direction;
            }
            // cutoff 180 means "not a spotlight"; encode it as -2 so the
            // shader's threshold test is immune to cos() rounding.
            const glm::vec4 spot_params(
                light.spot_cutoff >= 180.0f ? -2.0f : std::cos(glm::radians(light.spot_cutoff)),
                light.spot_exp, 0.0f, 0.0f);
            if (differs(spot_params, values.light_spot_params[i])) {
                if (locations.light_spot_params[i] >= 0)
                    g_glFuncs.glUniform2fv(locations.light_spot_params[i], 1, glm::value_ptr(spot_params));
                values.light_spot_params[i] = spot_params;
            }
        }
    }

    for (int i = 0; i < MAX_TEX; ++i) {
        // defects-plan.md 1.7: a unit sampling a 3D or cube texture still
        // needs its sampler uniform bound to the right unit index, not just
        // 2D units.
        if (active_texture_target(fpe_state, i) == texture_target_kind_t::none) continue;

        if (first_upload && locations.sampler[i] >= 0) g_glFuncs.glUniform1i(locations.sampler[i], i);

        const auto& texture_matrix = fpe_uniform.transformation.texture_matrices[i];
        if (differs(texture_matrix, values.texture_matrix[i])) {
            if (locations.texture_matrix[i] >= 0) {
                g_glFuncs.glUniformMatrix4fv(locations.texture_matrix[i], 1, GL_FALSE,
                                             glm::value_ptr(texture_matrix));
            }
            values.texture_matrix[i] = texture_matrix;
        }

        const auto& env_color = fpe_uniform.texture_env[i].color;
        if (differs(env_color, values.texture_env_color[i])) {
            if (locations.texture_env_color[i] >= 0)
                g_glFuncs.glUniform4fv(locations.texture_env_color[i], 1, glm::value_ptr(env_color));
            values.texture_env_color[i] = env_color;
        }

        const GLfloat lod_bias = effective_lod_bias(i);
        if (differs(lod_bias, values.lod_bias[i])) {
            if (locations.lod_bias[i] >= 0) g_glFuncs.glUniform1f(locations.lod_bias[i], lod_bias);
            values.lod_bias[i] = lod_bias;
        }

        if (locations.texgen_obj_planes[i] >= 0 &&
            (first_upload || std::memcmp(fpe_uniform.texgen_object_plane[i], values.texgen_obj_planes[i],
                                         sizeof(values.texgen_obj_planes[i])) != 0)) {
            g_glFuncs.glUniform4fv(locations.texgen_obj_planes[i], 4,
                                   glm::value_ptr(fpe_uniform.texgen_object_plane[i][0]));
            std::memcpy(values.texgen_obj_planes[i], fpe_uniform.texgen_object_plane[i],
                        sizeof(values.texgen_obj_planes[i]));
        }
        if (locations.texgen_eye_planes[i] >= 0 &&
            (first_upload || std::memcmp(fpe_uniform.texgen_eye_plane[i], values.texgen_eye_planes[i],
                                         sizeof(values.texgen_eye_planes[i])) != 0)) {
            g_glFuncs.glUniform4fv(locations.texgen_eye_planes[i], 4,
                                   glm::value_ptr(fpe_uniform.texgen_eye_plane[i][0]));
            std::memcpy(values.texgen_eye_planes[i], fpe_uniform.texgen_eye_plane[i],
                        sizeof(values.texgen_eye_planes[i]));
        }
    }

    if (fpe_state.fpe_bools.fog_enable) {
        const auto send_float = [first_upload](GLint location, GLfloat value, GLfloat& previous) {
            if (!first_upload && value == previous) return;
            if (location >= 0) g_glFuncs.glUniform1f(location, value);
            previous = value;
        };
        if (differs(fpe_uniform.fog_color, values.fog_color)) {
            if (locations.fog_color >= 0)
                g_glFuncs.glUniform4fv(locations.fog_color, 1, glm::value_ptr(fpe_uniform.fog_color));
            values.fog_color = fpe_uniform.fog_color;
        }
        send_float(locations.fog_density, fpe_uniform.fog_density, values.fog_density);
        send_float(locations.fog_start, fpe_uniform.fog_start, values.fog_start);
        send_float(locations.fog_end, fpe_uniform.fog_end, values.fog_end);
    }

    // Alpha test rides a uniform instead of the program key: 0 disables the
    // shader branch (also the GL_ALWAYS encoding), 1..7 are
    // GL_NEVER..GL_GEQUAL. MC's GUI toggles GL_ALPHA_TEST around every
    // widget; baking the state into the key made that a program switch per
    // widget.
    GLint want_alpha_func = 0;
    if (fpe_state.fpe_bools.alpha_test_enable && fpe_state.alpha_func >= GL_NEVER &&
        fpe_state.alpha_func <= GL_GEQUAL) {
        want_alpha_func = static_cast<GLint>(fpe_state.alpha_func - GL_NEVER) + 1;
    }
    if (locations.alpha_func >= 0 && (first_upload || values.alpha_func != want_alpha_func)) {
        g_glFuncs.glUniform1i(locations.alpha_func, want_alpha_func);
        values.alpha_func = want_alpha_func;
    }
    if (want_alpha_func != 0 && (first_upload || fpe_uniform.alpha_ref != values.alpha_ref)) {
        if (locations.alpha_ref >= 0) g_glFuncs.glUniform1f(locations.alpha_ref, fpe_uniform.alpha_ref);
        values.alpha_ref = fpe_uniform.alpha_ref;
    }

    for (int i = 0; i < 6; ++i) {
        if (!fpe_state.fpe_bools.clip_plane_enable[i] || locations.clip_planes[i] < 0) continue;
        const glm::vec4 plane(fpe_uniform.clip_planes[i]);
        if (first_upload || std::memcmp(&plane, &values.clip_planes[i], sizeof(plane)) != 0) {
            g_glFuncs.glUniform4fv(locations.clip_planes[i], 1, glm::value_ptr(plane));
            values.clip_planes[i] = plane;
        }
    }

    if (fpe_state.fpe_bools.polygon_stipple_enable && locations.polygon_stipple_rows >= 0 &&
        (first_upload || std::memcmp(fpe_uniform.polygon_stipple_rows, values.polygon_stipple_rows,
                                     sizeof(values.polygon_stipple_rows)) != 0)) {
        g_glFuncs.glUniform1uiv(locations.polygon_stipple_rows, 32, fpe_uniform.polygon_stipple_rows);
        std::memcpy(values.polygon_stipple_rows, fpe_uniform.polygon_stipple_rows,
                    sizeof(values.polygon_stipple_rows));
    }

    if ((first_upload || fpe_uniform.point_size != values.point_size) && locations.point_size >= 0) {
        g_glFuncs.glUniform1f(locations.point_size, fpe_uniform.point_size);
        values.point_size = fpe_uniform.point_size;
    }
    if (fpe_state.point_attenuation_active) {
        if ((first_upload || fpe_uniform.point_size_min != values.point_size_min) &&
            locations.point_size_min >= 0) {
            g_glFuncs.glUniform1f(locations.point_size_min, fpe_uniform.point_size_min);
            values.point_size_min = fpe_uniform.point_size_min;
        }
        if ((first_upload || fpe_uniform.point_size_max != values.point_size_max) &&
            locations.point_size_max >= 0) {
            g_glFuncs.glUniform1f(locations.point_size_max, fpe_uniform.point_size_max);
            values.point_size_max = fpe_uniform.point_size_max;
        }
        if (differs(fpe_uniform.point_distance_attenuation,
                    values.point_distance_attenuation)) {
            if (locations.point_distance_attenuation >= 0) {
                g_glFuncs.glUniform3fv(locations.point_distance_attenuation, 1,
                                       glm::value_ptr(fpe_uniform.point_distance_attenuation));
            }
            values.point_distance_attenuation = fpe_uniform.point_distance_attenuation;
        }
        if ((first_upload || fpe_uniform.point_fade_threshold_size != values.point_fade_threshold) &&
            locations.point_fade_threshold >= 0) {
            g_glFuncs.glUniform1f(locations.point_fade_threshold, fpe_uniform.point_fade_threshold_size);
            values.point_fade_threshold = fpe_uniform.point_fade_threshold_size;
        }
    }

    // defects-plan-2.md 2.2/2.3/2.4: recomputed every draw, not just on
    // state change - the same cached program can serve a GL_POINTS draw
    // immediately followed by a GL_TRIANGLES one with everything else held
    // constant, and IsPointPrimitive has to track that per draw call.
    if (locations.is_point_primitive >= 0) {
        const GLint is_point = fpe_state.fpe_draw.primitive == GL_POINTS ? 1 : 0;
        if (first_upload || is_point != values.is_point_primitive) {
            g_glFuncs.glUniform1i(locations.is_point_primitive, is_point);
            values.is_point_primitive = is_point;
        }
    }
    if (locations.point_sprite_lower_left_origin >= 0) {
        const GLint lower_left = fpe_state.point_sprite_coord_origin == GL_LOWER_LEFT ? 1 : 0;
        if (first_upload || lower_left != values.point_sprite_lower_left_origin) {
            g_glFuncs.glUniform1i(locations.point_sprite_lower_left_origin, lower_left);
            values.point_sprite_lower_left_origin = lower_left;
        }
    }

    values.initialized = true;
}

GLfloat glstate_t::effective_lod_bias(int unit) const {
    GLfloat lod_bias = fpe_uniform.texture_env[unit].lod_bias;
    if (!texture_lod_bias.empty()) {
        // The bound texture's own bias, where the wrapper keeps it
        // (texture_lod_bias, GLES backends): GL samples with the sum.
        GLenum target = GL_NONE;
        switch (active_texture_target(fpe_state, unit)) {
        case texture_target_kind_t::tex2d: target = GL_TEXTURE_2D; break;
        case texture_target_kind_t::tex3d: target = GL_TEXTURE_3D; break;
        case texture_target_kind_t::cube: target = GL_TEXTURE_CUBE_MAP; break;
        case texture_target_kind_t::none: break;
        }
        if (target != GL_NONE) {
            const auto it = texture_lod_bias.find(sfpewLogicalTextureBindingForUnit(GL_TEXTURE0 + unit, target));
            if (it != texture_lod_bias.end()) lod_bias += it->second;
        }
    }
    return lod_bias;
}

void glstate_t::resync_texture_lod_bias() {
    for (int i = 0; i < MAX_TEX; ++i) {
        fpe_state.fpe_bools.texture_lod_biased[i] =
            active_texture_target(fpe_state, i) != texture_target_kind_t::none && effective_lod_bias(i) != 0.0f;
    }
}

void glstate_t::resync_texture_shadow_sample() {
    // No texture has a compare mode set - the common case, and every draw
    // asks - so no unit samples as a shadow and no binding needs looking up.
    if (texture_compare_mode.empty()) {
        for (int i = 0; i < MAX_TEX; ++i) fpe_state.fpe_bools.texture_shadow_sample[i] = false;
        return;
    }
    for (int i = 0; i < MAX_TEX; ++i) {
        bool shadow = false;
        // Cube/3D units are out of scope for this codegen (fpe_shadergen.cpp
        // has no shadow-cube/shadow-3D sampler arm) - a documented cut, not a
        // silent one.
        if (active_texture_target(fpe_state, i) == texture_target_kind_t::tex2d) {
            const GLuint texture =
                sfpewLogicalTextureBindingForUnit(GL_TEXTURE0 + i, GL_TEXTURE_2D);
            const auto it = texture_compare_mode.find(texture);
            const GLenum mode = it == texture_compare_mode.end() ? GL_NONE : it->second;
            // GL_COMPARE_R_TO_TEXTURE (ARB_shadow) and GL_COMPARE_REF_TO_TEXTURE
            // (core) are the same 0x884E; both spellings reach here verbatim
            // through glTexParameter*.
            shadow = mode == GL_COMPARE_R_TO_TEXTURE;
        }
        fpe_state.fpe_bools.texture_shadow_sample[i] = shadow;
    }
}

program_key_t glstate_t::program_hash(const vertex_pointer_array_t& va) {
    // This executes for every fixed-function draw. The caller has already
    // normalized the vertex array, so avoid two heap allocations and a second
    // normalization just to build the shader-program key.
    resync_texture_shadow_sample();
    resync_texture_lod_bias();
    const auto& sizes = fpe_state.fpe_draw.current_data.sizes;

    // Canonical parameter values: a parameter the generator does not read under
    // the current enables must not participate, or an app that sets fog_mode
    // with fog off mints a key for a byte-identical shader. These MUST match
    // what the hash below feeds and what gets stored into the cache, otherwise
    // the cache misses on every draw (the comparison would see the raw value
    // while the store kept the canonical one).
    const auto& bools_now = fpe_state.fpe_bools;
    const GLenum canon_fog_mode = bools_now.fog_enable ? fpe_state.fog_mode : 0;
    const GLint canon_fog_index = bools_now.fog_enable ? fpe_state.fog_index : 0;
    const GLenum canon_fog_coord_src = bools_now.fog_enable ? fpe_state.fog_coord_src : 0;
    // The distance mode only shapes a fog computed from the fragment depth.
    const GLenum canon_fog_distance_mode =
        bools_now.fog_enable && fpe_state.fog_coord_src != GL_FOG_COORD ? fpe_state.fog_distance_mode : 0;
    const GLenum canon_lm_color_ctrl =
        bools_now.lighting_enable ? fpe_state.light_model_color_ctrl : 0;
    const bool canon_lm_local_viewer =
        bools_now.lighting_enable ? fpe_state.light_model_local_viewer : false;
    const bool canon_lm_two_side = bools_now.lighting_enable ? fpe_state.light_model_two_side : false;
    const GLenum canon_cm_face =
        bools_now.color_material_enable ? fpe_state.color_material_face : 0;
    const GLenum canon_cm_mode =
        bools_now.color_material_enable ? fpe_state.color_material_mode : 0;

    // The way that answered last goes first: a renderer drawing many
    // objects in one state hits it again, and checking the others first
    // costs a partial comparison each.
    for (int probe = 0; probe < kProgramHashCacheWays; ++probe) {
    const int way = (program_hash_cache_mru + probe) % kProgramHashCacheWays;
    const auto& cache = program_hash_cache[way];
    bool matches = cache.valid && cache.enabled_pointers == va.enabled_pointers &&
                   cache.client_active_texture == fpe_state.client_active_texture &&
                   cache.fog_mode == canon_fog_mode &&
                   cache.fog_index == canon_fog_index &&
                   cache.fog_coord_src == canon_fog_coord_src &&
                   cache.fog_distance_mode == canon_fog_distance_mode &&
                   cache.shade_model == fpe_state.shade_model &&
                   cache.point_attenuation_active == fpe_state.point_attenuation_active &&
                   cache.light_model_color_ctrl == canon_lm_color_ctrl &&
                   cache.light_model_local_viewer == canon_lm_local_viewer &&
                   cache.light_model_two_side == canon_lm_two_side &&
                   cache.color_material_face == canon_cm_face &&
                   cache.color_material_mode == canon_cm_mode;

    // Every slot's constant size takes part, enabled or not: one block
    // compare instead of one per slot.
    if (matches) matches = std::memcmp(&cache.constant_sizes, &sizes, sizeof(sizes)) == 0;
    if (matches) {
        for (int i = 0; i < VERTEX_POINTER_COUNT; ++i) {
            const bool enabled = ((va.enabled_pointers >> i) & 1u) != 0;
            if (!enabled && sizes.data[i] <= 0) continue;

            const auto& attribute = va.attributes[i];
            const auto& previous = cache.vertices[i];
            if (previous.usage != attribute.usage ||
                (enabled && (previous.size != attribute.size || previous.type != attribute.type ||
                             previous.normalized != attribute.normalized ||
                             previous.bgra != attribute.bgra))) {
                matches = false;
                break;
            }
        }
    }

    const auto& bools = fpe_state.fpe_bools;
    // One block compare against the SAME enable block the hash digests, so the fast path cannot disagree with the hash about which
    // enables matter. The field-by-field version this replaces silently
    // omitted texture_gen_enable, the clip planes and the stipples: a
    // sphere-map texgen toggling with the view (an enchantment glint
    // entering the frame) then HIT the cache and drew the whole
    // fixed-function chain with the previous program - lighting broken
    // from some camera angles and fine from others.
    if (matches) {
        matches = std::memcmp(&cache.bools, &bools, sizeof(bools)) == 0;
    }
    // Every unit's env mode is in the key (the hash digests the whole
    // array), so all of them compare - as one block.
    if (matches) {
        static_assert(sizeof(cache.texture_env_mode) == sizeof(fpe_state.texture_env_mode));
        matches = std::memcmp(cache.texture_env_mode, fpe_state.texture_env_mode,
                              sizeof(cache.texture_env_mode)) == 0;
    }
    if (matches) {
        for (int i = 0; i < MAX_TEX; ++i) {
            // defects-plan.md 1.7: a 3D or cube unit can also run GL_COMBINE,
            // so it must not skip the staleness check below.
            if (active_texture_target(fpe_state, i) == texture_target_kind_t::none) continue;
            // COMBINE and texgen bake parameters into the generated source.
            // Both are mirrored here, so a multi-stage setup keeps the fast
            // path as long as those parameters hold still.
            if (fpe_state.texture_env_mode[i] == GL_COMBINE &&
                !(cache.combiners[i] == sfpewCombinerSignature(fpe_uniform.texture_env[i]))) {
                matches = false;
                break;
            }
            if ((bools.texture_gen_enable[i][0] || bools.texture_gen_enable[i][1] ||
                 bools.texture_gen_enable[i][2] || bools.texture_gen_enable[i][3]) &&
                std::memcmp(cache.texture_gen_mode[i], fpe_state.texture_gen_mode[i],
                            sizeof(cache.texture_gen_mode[i])) != 0) {
                matches = false;
                break;
            }
        }
    }
    if (matches) {
        SFPEW_PERF_COUNT(program_key_fast);
        program_hash_cache_mru = way;
        return cache.hash;
    }
    }

    SFPEW_PERF_COUNT(program_key_hashed);
    // Two independent hash passes form the 128-bit key.
    struct dual_hash_t {
        XXHash64 lo{glstate_t::s_hash_seed};
        XXHash64 hi{glstate_t::s_hash_seed2};
        void add(const void* data, uint64_t length) {
            lo.add(data, length);
            hi.add(data, length);
        }
    } hash;

    for (int i = 0; i < VERTEX_POINTER_COUNT; ++i) {
        const bool enabled = ((va.enabled_pointers >> i) & 1u) != 0;
        if (!enabled && fpe_state.fpe_draw.current_data.sizes.data[i] <= 0) continue;

        hash.add(&i, sizeof(i));
        hash.add(&enabled, sizeof(enabled));
        const auto& attr = va.attributes[i];

        if (enabled)
            hash.add(&attr.size, sizeof(attr.size));
        else
            hash.add(&fpe_state.fpe_draw.current_data.sizes.data[i],
                     sizeof(fpe_state.fpe_draw.current_data.sizes.data[i]));

        hash.add(&attr.usage, sizeof(attr.usage));
        if (enabled) {
            hash.add(&attr.type, sizeof(attr.type));
            hash.add(&attr.normalized, sizeof(attr.normalized));
            // A BGRA array makes the generated shader swizzle, so it must not
            // share a program with an otherwise identical RGBA one.
            hash.add(&attr.bgra, sizeof(attr.bgra));
        } else {
            const GLenum type = GL_FLOAT;
            hash.add(&type, sizeof(type));
        }
    }

    hash.add(&fpe_state.client_active_texture, sizeof(fpe_state.client_active_texture));
    // Canonicalized above: only state the generator reads under the current
    // enables participates, and the values fed here are the same ones the
    // comparison tested and the store below keeps.
    hash.add(&canon_fog_mode, sizeof(canon_fog_mode));
    hash.add(&canon_fog_index, sizeof(canon_fog_index));
    hash.add(&canon_fog_coord_src, sizeof(canon_fog_coord_src));
    hash.add(&canon_fog_distance_mode, sizeof(canon_fog_distance_mode));
    hash.add(&fpe_state.shade_model, sizeof(fpe_state.shade_model));
    hash.add(&fpe_state.point_attenuation_active, sizeof(fpe_state.point_attenuation_active));
    hash.add(&canon_lm_color_ctrl, sizeof(canon_lm_color_ctrl));
    hash.add(&canon_lm_local_viewer, sizeof(canon_lm_local_viewer));
    hash.add(&canon_lm_two_side, sizeof(canon_lm_two_side));
    hash.add(&canon_cm_face, sizeof(canon_cm_face));
    hash.add(&canon_cm_mode, sizeof(canon_cm_mode));

    // GL_ALPHA_TEST is a program input, the comparison is not: the function
    // and reference stay uniforms (send_uniforms), so glAlphaFunc never
    // mints a program, but only a program drawn with the test enabled
    // carries its discard. A discard anywhere in a fragment shader costs
    // early depth/stencil testing on tilers - Mali drops early-ZS and
    // forward pixel kill for the whole draw - so opaque geometry drawn
    // with the test off must not pay for it.
    hash.add(&fpe_state.fpe_bools, sizeof(fpe_state.fpe_bools));

    hash.add(&fpe_state.texture_env_mode, sizeof(fpe_state.texture_env_mode));
    hash.add(&fpe_state.texture_gen_mode, sizeof(fpe_state.texture_gen_mode));

    for (int i = 0; i < MAX_TEX; ++i) {
        if (active_texture_target(fpe_state, i) == texture_target_kind_t::none ||
            fpe_state.texture_env_mode[i] != GL_COMBINE)
            continue;
        const auto& env = fpe_uniform.texture_env[i];
        hash.add(&env.combine_rgb, sizeof(env.combine_rgb));
        hash.add(&env.combine_alpha, sizeof(env.combine_alpha));
        hash.add(&env.source_rgb, sizeof(env.source_rgb));
        hash.add(&env.source_alpha, sizeof(env.source_alpha));
        hash.add(&env.operand_rgb, sizeof(env.operand_rgb));
        hash.add(&env.operand_alpha, sizeof(env.operand_alpha));
        hash.add(&env.rgb_scale, sizeof(env.rgb_scale));
        hash.add(&env.alpha_scale, sizeof(env.alpha_scale));
    }

    auto& cache = program_hash_cache[program_hash_cache_next];
    program_hash_cache_mru = program_hash_cache_next;
    program_hash_cache_next = (program_hash_cache_next + 1) % kProgramHashCacheWays;
    cache.valid = true;
    cache.enabled_pointers = va.enabled_pointers;
    cache.constant_sizes = sizes;
    for (int i = 0; i < VERTEX_POINTER_COUNT; ++i) {
        cache.vertices[i].size = va.attributes[i].size;
        cache.vertices[i].usage = va.attributes[i].usage;
        cache.vertices[i].type = va.attributes[i].type;
        cache.vertices[i].normalized = va.attributes[i].normalized;
        cache.vertices[i].bgra = va.attributes[i].bgra;
    }
    cache.client_active_texture = fpe_state.client_active_texture;
    cache.fog_mode = canon_fog_mode;
    cache.fog_index = canon_fog_index;
    cache.fog_coord_src = canon_fog_coord_src;
    cache.fog_distance_mode = canon_fog_distance_mode;
    cache.shade_model = fpe_state.shade_model;
    cache.point_attenuation_active = fpe_state.point_attenuation_active;
    cache.light_model_color_ctrl = canon_lm_color_ctrl;
    cache.light_model_local_viewer = canon_lm_local_viewer;
    cache.light_model_two_side = canon_lm_two_side;
    cache.color_material_face = canon_cm_face;
    cache.color_material_mode = canon_cm_mode;
    cache.bools = fpe_state.fpe_bools; // the same block the hash above digested
    for (int i = 0; i < MAX_TEX; ++i) {
        cache.texture_env_mode[i] = fpe_state.texture_env_mode[i];
        cache.combiners[i] = sfpewCombinerSignature(fpe_uniform.texture_env[i]);
        std::memcpy(cache.texture_gen_mode[i], fpe_state.texture_gen_mode[i],
                    sizeof(cache.texture_gen_mode[i]));
    }
    cache.hash = {hash.lo.hash(), hash.hi.hash()};
    return cache.hash;
}

program_t& glstate_t::get_or_generate_program(const program_key_t& key,
                                              const vertex_pointer_array_t* layout) {
    // LOG()
    if (last_program != nullptr && last_program_key == key) return *last_program;

    auto it = fpe_programs.find(key);
    if (it == fpe_programs.end()) {
        // LOG_D("Generating new shader: 0x%x", key)
        // The generator reads the layout from the state it is given; lend it
        // the caller's for the length of the generation (a miss, so rare).
        vertex_pointer_array_t displaced;
        if (layout != nullptr) {
            displaced = fpe_state.normalized_vpa;
            fpe_state.normalized_vpa = *layout;
        }
        program_t program = [&] {
            SFPEW_PERF_TIME(program_generate);
            fpe_shader_generator gen(fpe_state);
            return gen.generate_program();
        }();
        if (layout != nullptr) fpe_state.normalized_vpa = displaced;
        const int generated = program.get_program();
        if (generated > 0) internal_programs.insert(generated);
        it = fpe_programs.emplace(key, std::move(program)).first;
    } else {
        // LOG_D("Using existing shader: 0x%x", key)
    }

    last_program_key = key;
    last_program = &it->second;
    return it->second;
}

bool glstate_t::get_vao(const program_key_t& key, GLuint* vao) {
    // LOG()
    if (fpe_vaos.find(key) == fpe_vaos.end()) {
        return false;
    }

    if (vao) *vao = fpe_vaos[key];
    return true;
}

void glstate_t::save_vao(const program_key_t& key, const GLuint vao) {
    // LOG()
    fpe_vaos[key] = vao;
}

namespace {
// What to hand the driver for this array's component count. Desktop GL takes
// GL_BGRA and reorders the components itself; GLES has no such format, so it
// gets a plain four-component array and the generated shader does the
// reordering (fpe_shadergen).
GLint backendAttribSize(const vertexattribute_t& attribute) {
    return attribute.bgra && sfpewBackendTakesBgra() ? (GLint)GL_BGRA : attribute.size;
}
} // namespace

void glstate_t::send_current_attrib(GLuint index, GLfloat x, GLfloat y, GLfloat z, GLfloat w) {
    const GLfloat value[4] = {x, y, z, w};
    if (index >= kTrackedCurrentAttribs) {
        g_glFuncs.glVertexAttrib4fv(index, value);
        return;
    }
    auto& known = backend_current_attribs[index];
    if (known.known && std::memcmp(known.value, value, sizeof value) == 0) {
        SFPEW_PERF_COUNT(redundant_current_attrib);
        return;
    }
    g_glFuncs.glVertexAttrib4fv(index, value);
    known.known = true;
    std::memcpy(known.value, value, sizeof value);
}

bool glstate_t::send_vertex_attributes(const vertex_pointer_array_t& va, GLuint array_buffer,
                                       GLintptr binding_offset, GLsizei binding_stride) {
    const GLsizei stride = binding_stride >= 0 ? binding_stride : va.stride;
    // LOG()

    //    auto& va = fpe_state.vertexpointer_array;
    // No dirty early-out here. Before the normalized-layout cache this
    // function saw a freshly rebuilt (always-dirty) copy every draw, so a
    // !dirty return was dead code; with the cache a REUSED layout arrives
    // with dirty long cleared, and the work that still must happen per draw
    // is exactly what follows - the binding-triple compare and the
    // per-attribute compares, which are themselves the cheap deduplicators.
    // Returning on !dirty skipped the buffer rebind after every source
    // switch (caught by smoke_draw_batch / smoke_dlist_no_state_leak).

    bool use_separate_binding = g_glFuncs.glBindVertexBuffer != nullptr &&
                                g_glFuncs.glVertexAttribFormat != nullptr &&
                                g_glFuncs.glVertexAttribBinding != nullptr && stride > 0;
    if (use_separate_binding) {
        for (int i = 0; i < VERTEX_POINTER_COUNT; ++i) {
            if (((va.enabled_pointers >> i) & 1u) == 0) continue;
            const auto& attribute = va.attributes[i];
            const uintptr_t relative_offset = reinterpret_cast<uintptr_t>(attribute.pointer);
            if (attribute.size < 1 || attribute.size > 4 || attribute.type == GL_DOUBLE ||
                relative_offset > 2047u) {
                use_separate_binding = false;
                break;
            }
        }
    }

    if (use_separate_binding) {
        if (!fpe_vertex_binding_valid || fpe_vertex_binding_buffer != array_buffer ||
            fpe_vertex_binding_offset != binding_offset || fpe_vertex_binding_stride != stride) {
            g_glFuncs.glBindVertexBuffer(0, array_buffer, binding_offset, stride);
            fpe_vertex_binding_valid = true;
            fpe_vertex_binding_buffer = array_buffer;
            fpe_vertex_binding_offset = binding_offset;
            fpe_vertex_binding_stride = stride;
        }
    } else {
        // Legacy glVertexAttribPointer assigns its own binding state, including
        // binding zero for attribute zero. Re-establish the shared binding if a
        // later draw can use the separate-format fast path again.
        fpe_vertex_binding_valid = false;
    }

    // Physical attribute indices this draw actually accounts for. cidx() only
    // assigns an index to a slot that is enabled OR carries a constant size, so
    // when the enabled set SHRINKS between draws the indices above the new high
    // water mark belong to no slot at all - the loop below never visits them and
    // would leave them enabled with the previous layout's format. A stale index
    // then reads at its old relative offset against the new (smaller) stride,
    // i.e. past the end of every vertex. RenderDoc caught exactly this: attr 2
    // left enabled at relativeoffset 12 against a 12-byte position-only stride,
    // so every texcoord fetched the following vertex's position.
    uint64_t claimed_indices = 0;

    const auto& constant_sizes = fpe_state.fpe_draw.current_data.sizes;
    for (int i = 0; i < VERTEX_POINTER_COUNT; ++i) {
        bool enabled = ((va.enabled_pointers >> i) & 1);
        // A disabled slot with no current value to send and no attribute
        // index of its own has nothing below to do: most of the 23, on a
        // typical draw.
        if (!enabled && constant_sizes.data[i] <= 0 && va.cidx(i) == ~0u) continue;

        auto& vp = va.attributes[i];
        if (enabled) {
            const GLuint index = va.cidx(i);
            if (index < 64u) claimed_indices |= 1ull << index;
            auto& cached = fpe_vertex_attributes[index];
            if (use_separate_binding) {
                if (!cached.pointer_valid || !cached.separate_binding || cached.size != vp.size ||
                    cached.type != vp.type || cached.normalized != vp.normalized ||
                    cached.pointer != vp.pointer) {
                    const auto relative_offset = static_cast<GLuint>(reinterpret_cast<uintptr_t>(vp.pointer));
                    g_glFuncs.glVertexAttribFormat(index, backendAttribSize(vp), vp.type,
                                                   vp.normalized, relative_offset);
                    g_glFuncs.glVertexAttribBinding(index, 0);
                    cached.pointer_valid = true;
                    cached.separate_binding = true;
                    cached.size = vp.size;
                    cached.type = vp.type;
                    cached.normalized = vp.normalized;
                    cached.stride = vp.stride;
                    cached.pointer = vp.pointer;
                }
            } else {
                const void* effective_pointer = reinterpret_cast<const void*>(
                    reinterpret_cast<uintptr_t>(vp.pointer) + static_cast<uintptr_t>(binding_offset));
                if (!cached.pointer_valid || cached.separate_binding || cached.array_buffer != array_buffer ||
                    cached.size != vp.size || cached.type != vp.type || cached.normalized != vp.normalized ||
                    cached.stride != vp.stride || cached.pointer != effective_pointer) {
                    g_glFuncs.glVertexAttribPointer(index, backendAttribSize(vp), vp.type,
                                                    vp.normalized, vp.stride,
                                                    effective_pointer);
                    cached.pointer_valid = true;
                    cached.separate_binding = false;
                    cached.array_buffer = array_buffer;
                    cached.size = vp.size;
                    cached.type = vp.type;
                    cached.normalized = vp.normalized;
                    cached.stride = vp.stride;
                    cached.pointer = effective_pointer;
                }
            }

            if (!cached.enable_known || !cached.enabled) {
                g_glFuncs.glEnableVertexAttribArray(index);
                cached.enable_known = true;
                cached.enabled = true;
            }
            if (index < 64u) forget_current_attribs(1ull << index);

            // LOG_D("attrib #%d, cidx #%u: type = %s, size = %d, stride = %d, usage = %s, ptr = %p", i, va.cidx(i),
            //      glEnumToString(vp.type), vp.size, vp.stride, glEnumToString(vp.usage), vp.pointer)
        } else {
            switch (idx2vp(i)) {
            case GL_COLOR_ARRAY:
                if (fpe_state.fpe_draw.current_data.sizes.color_size > 0) {
                    const auto& v = fpe_state.fpe_draw.current_data.color;
                    // LOG_D("attrib #%d, cidx #%u: type = %s, usage = %s, value = (%.2f, %.2f, %.2f, %.2f) (disabled)",
                    // i,
                    //      va.cidx(i), glEnumToString(vp.type), glEnumToString(vp.usage), v[0], v[1], v[2], v[3])

                    send_current_attrib(va.cidx(i), v[0], v[1], v[2], v[3]);
                }
                break;
            case GL_NORMAL_ARRAY:
                if (fpe_state.fpe_draw.current_data.sizes.normal_size > 0) {
                    const auto& v = fpe_state.fpe_draw.current_data.normal;
                    // LOG_D("attrib #%d, cidx #%u: type = %s, usage = %s, value = (%.2f, %.2f, %.2f) (disabled)", i,
                    //      va.cidx(i), glEnumToString(vp.type), glEnumToString(vp.usage), v[0], v[1], v[2])

                    send_current_attrib(va.cidx(i), v[0], v[1], v[2], 1.0f);
                }
                break;
            default:
                // A disabled texture-coordinate array consumes the current
                // coordinate for that unit. Minecraft uses this path for the
                // entity lightmap via glMultiTexCoord* rather than a second
                // client array.
                if (i >= 7 && i < 7 + MAX_TEX) {
                    const int textureUnit = i - 7;
                    if (fpe_state.fpe_draw.current_data.sizes.texcoord_size[textureUnit] > 0) {
                        const auto& v = fpe_state.fpe_draw.current_data.texcoord[textureUnit];
                        send_current_attrib(va.cidx(i), v[0], v[1], v[2], v[3]);
                    }
                }
                break;
            }

            if (va.cidx(i) != ~0u) {
                if (va.cidx(i) < 64u) claimed_indices |= 1ull << va.cidx(i);
                auto& cached = fpe_vertex_attributes[va.cidx(i)];
                if (!cached.enable_known || cached.enabled) {
                    g_glFuncs.glDisableVertexAttribArray(va.cidx(i));
                    cached.enable_known = true;
                    cached.enabled = false;
                }
            }
        }
    }

    // Retire indices the previous layout enabled that no slot claims now. Only
    // indices we positively know are enabled are touched: an untracked index may
    // be past GL_MAX_VERTEX_ATTRIBS (VERTEX_POINTER_COUNT is 7 + MAX_TEX = 23,
    // above the usual 16) and disabling it would raise GL_INVALID_VALUE.
    for (GLuint index = 0; index < VERTEX_POINTER_COUNT; ++index) {
        if (index < 64u && ((claimed_indices >> index) & 1ull)) continue;
        auto& cached = fpe_vertex_attributes[index];
        if (!cached.enable_known || !cached.enabled) continue;
        g_glFuncs.glDisableVertexAttribArray(index);
        cached.enabled = false;
        // The format left behind describes the retired layout; force a
        // re-specify if this index is claimed again later.
        cached.pointer_valid = false;
    }

    return true;
}
