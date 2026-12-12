// SimpleFPEWrapper - SimpleFPEWrapper/texture_names.cpp
// Copyright (c) 2026 MobileGL-Dev
// Licensed under the GNU Lesser General Public License v3.0:
//   https://www.gnu.org/licenses/gpl-3.0.txt
//   https://www.gnu.org/licenses/lgpl-3.0.txt
// SPDX-License-Identifier: LGPL-3.0-only
// End of Source File Header

// Texture names over a backend that only accepts names it generated.
//
// GL 2.1 - and every GLES - lets glBindTexture take any name: one that was
// never generated, or one already deleted, simply gets a new texture object.
// A core profile (and any forward-compatible context) does not: it raises
// GL_INVALID_OPERATION and keeps the old binding, so the glTexImage that
// follows lands on whatever was bound before. Minecraft 1.12.2 relies on the
// legacy rule for every texture it allocates - TextureUtil.allocateTextureImpl
// deletes the name it has just generated and then binds it again - and over
// NVIDIA's core profile no texture ever got storage: every frame was black.
//
// The name cannot be re-created as itself. No core command makes an object
// under a chosen name, and drivers do not hand a freed name straight back
// (NVIDIA reissues one only after several further generations). So a name
// the backend would reject is bound to a fresh backend texture instead, and
// the pair is kept as an alias. Every name an app got from glGenTextures and
// still holds stays identical to the backend's, which is all a well-behaved
// app ever uses: the alias tables stay empty and every translation is a
// check of one flag.
//
// Inside the wrapper every texture name is the BACKEND's: the binding shadow,
// the per-texture metadata keyed by it, everything the wrapper binds itself.
// Names are translated only where an app hands one in (bind, delete,
// glIsTexture, framebuffer attachment, residency and priority) or gets one
// back (the binding queries, a framebuffer attachment's object name).
// Commands newer than the legacy frontends this exists for - image units,
// glCopyImageSubData, texture views, direct state access - are not
// translated: an app using them generates its names.
//
// The tables are process-wide, like display-list definitions: names belong
// to a share group, and the legacy frontends this serves have one. Two
// unshared contexts that each rebind a stale name would share one table.

#include "GL/gl.h"
#include "init.h"
#include "log.h"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {

constexpr GLenum kContextProfileMask = 0x9126;
constexpr GLint kContextCoreProfileBit = 0x00000001;
constexpr GLenum kContextFlags = 0x821E;
constexpr GLint kContextFlagForwardCompatibleBit = 0x00000001;

// Whether the backend refuses names it did not generate: a desktop context
// of GL 3.0 or later that is a core profile or forward-compatible (GL 3.0
// deprecated non-generated names; both drop what is deprecated). GLES and a
// compatibility profile keep the GL 2.1 rule and need none of this. Decided
// once, the first time a context is current, like the wrapper's other
// backend-identity answers.
bool backendRequiresGeneratedNames() {
    static std::atomic<int> cached{-1};
    const int known = cached.load(std::memory_order_relaxed);
    if (known >= 0) return known == 1;
    if (!sfpewEnsureBackend() || g_glFuncs.glGetString == nullptr || g_glFuncs.glGetIntegerv == nullptr)
        return false;
    const GLubyte* raw = g_glFuncs.glGetString(GL_VERSION);
    if (raw == nullptr) return false; // no context yet: decide later
    const char* version = reinterpret_cast<const char*>(raw);
    int major = 0, minor = 0;
    bool refuses = false;
    if (std::strstr(version, "OpenGL ES") == nullptr && std::sscanf(version, "%d.%d", &major, &minor) == 2 &&
        major >= 3) {
        GLint flags = 0;
        g_glFuncs.glGetIntegerv(kContextFlags, &flags);
        refuses = (flags & kContextFlagForwardCompatibleBit) != 0;
        if (!refuses && (major > 3 || minor >= 2)) {
            GLint profile = 0;
            g_glFuncs.glGetIntegerv(kContextProfileMask, &profile);
            refuses = (profile & kContextCoreProfileBit) != 0;
        }
    }
    cached.store(refuses ? 1 : 0, std::memory_order_relaxed);
    return refuses;
}

struct TextureNames {
    std::mutex mutex;
    // App names handed out by glGenTextures (or seen live in the backend)
    // and not deleted since: the backend knows these under the same name.
    // Indexed directly while names stay small, which drivers keep them.
    std::vector<bool> held;
    std::unordered_set<GLuint> held_large;
    // Aliases: an app name the backend would have rejected, and the backend
    // texture standing in for it - plus the way back for queries.
    std::unordered_map<GLuint, GLuint> to_backend;
    std::unordered_map<GLuint, GLuint> to_app;
    // Backend names that glGenTextures returned while the app was using them
    // as alias names. Handing such a name out would give the app two
    // textures under one name, so it stays reserved here until the alias
    // goes away.
    std::unordered_set<GLuint> parked;
    // Set once the first alias exists: translation is skipped until then.
    std::atomic<bool> any_alias{false};

    static constexpr GLuint kDirectLimit = 1u << 20;

    bool isHeld(GLuint name) const {
        if (name < kDirectLimit) return name < held.size() && held[name];
        return held_large.count(name) != 0;
    }
    void setHeld(GLuint name, bool value) {
        if (name < kDirectLimit) {
            if (name >= held.size()) {
                if (!value) return;
                held.resize(std::max<size_t>(name + 1, held.size() * 2));
            }
            held[name] = value;
        } else if (value) {
            held_large.insert(name);
        } else {
            held_large.erase(name);
        }
    }
};

TextureNames& names() {
    static TextureNames instance;
    return instance;
}

} // namespace

bool sfpewTextureNamesTranslated() { return backendRequiresGeneratedNames(); }

GLuint sfpewBackendTextureForBind(GLuint texture) {
    if (texture == 0 || !backendRequiresGeneratedNames()) return texture;
    TextureNames& t = names();
    std::lock_guard lock(t.mutex);
    if (t.any_alias.load(std::memory_order_relaxed)) {
        const auto alias = t.to_backend.find(texture);
        if (alias != t.to_backend.end()) return alias->second;
    }
    if (t.isHeld(texture)) return texture;

    // A name the app does not hold. One the backend has anyway - made by a
    // command that is not tracked here - is the app's to bind, unless it is
    // the backend texture behind some other name's alias.
    if (t.to_app.count(texture) == 0 && g_glFuncs.glIsTexture != nullptr &&
        g_glFuncs.glIsTexture(texture) == GL_TRUE) {
        t.setHeld(texture, true);
        return texture;
    }

    // Never generated, or deleted: GL 2.1 creates a texture here, the backend
    // would refuse. Stand a fresh one in for it.
    GLuint backend = 0;
    if (g_glFuncs.glGenTextures != nullptr) g_glFuncs.glGenTextures(1, &backend);
    if (backend == 0) return texture; // let the backend report the bind
    if (backend == texture) {
        t.setHeld(texture, true);
        return texture;
    }
    t.to_backend[texture] = backend;
    t.to_app[backend] = texture;
    t.any_alias.store(true, std::memory_order_relaxed);
    return backend;
}

GLuint sfpewBackendTextureName(GLuint texture) {
    if (texture == 0 || !backendRequiresGeneratedNames()) return texture;
    TextureNames& t = names();
    if (!t.any_alias.load(std::memory_order_relaxed)) return texture;
    std::lock_guard lock(t.mutex);
    const auto alias = t.to_backend.find(texture);
    return alias != t.to_backend.end() ? alias->second : texture;
}

GLuint sfpewAppTextureName(GLuint texture) {
    if (texture == 0 || !backendRequiresGeneratedNames()) return texture;
    TextureNames& t = names();
    if (!t.any_alias.load(std::memory_order_relaxed)) return texture;
    std::lock_guard lock(t.mutex);
    const auto app = t.to_app.find(texture);
    return app != t.to_app.end() ? app->second : texture;
}

GLsizei sfpewBackendTexturesForDelete(GLsizei n, const GLuint* textures, GLuint* backend) {
    TextureNames& t = names();
    std::lock_guard lock(t.mutex);
    GLsizei count = 0;
    for (GLsizei i = 0; i < n; ++i) {
        const GLuint name = textures[i];
        if (name == 0) continue;
        const auto alias = t.to_backend.find(name);
        if (alias != t.to_backend.end()) {
            backend[count++] = alias->second;
            t.to_app.erase(alias->second);
            t.to_backend.erase(alias);
            // The backend texture of the same name, held back while the app
            // used the name as an alias, can be released with it.
            if (t.parked.erase(name) != 0) backend[count++] = name;
            t.setHeld(name, false);
            continue;
        }
        // The backend texture behind another name's alias: the app holds
        // nothing under this name, so deleting it must not reach that one.
        if (t.to_app.count(name) != 0) continue;
        backend[count++] = name;
        t.setHeld(name, false);
    }
    return count;
}

void glGenTextures(GLsizei n, GLuint* textures) {
    if (!sfpewEnsureBackend() || g_glFuncs.glGenTextures == nullptr) return;
    g_glFuncs.glGenTextures(n, textures);
    if (n <= 0 || textures == nullptr || !backendRequiresGeneratedNames()) return;
    TextureNames& t = names();
    std::lock_guard lock(t.mutex);
    for (GLsizei i = 0; i < n; ++i) {
        // A backend name the app is already using as an alias name: keep it
        // reserved and hand out another.
        while (textures[i] != 0 && t.to_backend.count(textures[i]) != 0) {
            t.parked.insert(textures[i]);
            textures[i] = 0;
            g_glFuncs.glGenTextures(1, &textures[i]);
        }
        if (textures[i] != 0) t.setHeld(textures[i], true);
    }
}

GLboolean glIsTexture(GLuint texture) {
    if (!sfpewEnsureBackend() || g_glFuncs.glIsTexture == nullptr) return GL_FALSE;
    if (texture == 0) return GL_FALSE;
    if (backendRequiresGeneratedNames()) {
        TextureNames& t = names();
        if (t.any_alias.load(std::memory_order_relaxed)) {
            std::lock_guard lock(t.mutex);
            const auto alias = t.to_backend.find(texture);
            if (alias != t.to_backend.end()) return g_glFuncs.glIsTexture(alias->second);
            if (t.to_app.count(texture) != 0) return GL_FALSE;
        }
    }
    return g_glFuncs.glIsTexture(texture);
}
