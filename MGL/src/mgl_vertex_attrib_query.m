/*
 * mgl_vertex_attrib_query.m
 * MGL
 *
 * Implementation of the Vertex Attrib Query Subsystem.
 * See mgl_vertex_attrib_query.h for the API contract.
 */

#import "mgl_vertex_attrib_query.h"
#include <stdio.h>
#include <string.h>

#import "spirv_cross_c.h"   /* SPVC_RESOURCE_TYPE_STAGE_INPUT */

static GLuint mglVertexAttribTypeLocationSpan(GLuint type)
{
    switch (type) {
        case GL_FLOAT:
        case GL_FLOAT_VEC2:
        case GL_FLOAT_VEC3:
        case GL_FLOAT_VEC4:
        case GL_INT:
        case GL_INT_VEC2:
        case GL_INT_VEC3:
        case GL_INT_VEC4:
        case GL_UNSIGNED_INT:
        case GL_UNSIGNED_INT_VEC2:
        case GL_UNSIGNED_INT_VEC3:
        case GL_UNSIGNED_INT_VEC4:
        case GL_BOOL:
        case GL_BOOL_VEC2:
        case GL_BOOL_VEC3:
        case GL_BOOL_VEC4:
        case GL_DOUBLE:
        case GL_DOUBLE_VEC2:
            return 1u;
        case GL_DOUBLE_VEC3:
        case GL_DOUBLE_VEC4:
            return 2u;
        case GL_FLOAT_MAT2: return 2u;
        case GL_FLOAT_MAT3: return 3u;
        case GL_FLOAT_MAT4: return 4u;
        case GL_FLOAT_MAT2x3: return 2u;
        case GL_FLOAT_MAT2x4: return 2u;
        case GL_FLOAT_MAT3x2: return 3u;
        case GL_FLOAT_MAT3x4: return 3u;
        case GL_FLOAT_MAT4x2: return 4u;
        case GL_FLOAT_MAT4x3: return 4u;
        case GL_DOUBLE_MAT2:
        case GL_DOUBLE_MAT3:
        case GL_DOUBLE_MAT4:
        case GL_DOUBLE_MAT2x3:
        case GL_DOUBLE_MAT2x4:
        case GL_DOUBLE_MAT3x2:
        case GL_DOUBLE_MAT3x4:
        case GL_DOUBLE_MAT4x2:
        case GL_DOUBLE_MAT4x3:
            break;
        default:
            return 0u;
    }

    GLuint columns = 1u;
    GLuint rows = 1u;
    switch (type) {
        case GL_DOUBLE_VEC2: columns = 1u; rows = 2u; break;
        case GL_DOUBLE_VEC3: columns = 1u; rows = 3u; break;
        case GL_DOUBLE_VEC4: columns = 1u; rows = 4u; break;
        case GL_DOUBLE_MAT2: columns = 2u; rows = 2u; break;
        case GL_DOUBLE_MAT3: columns = 3u; rows = 3u; break;
        case GL_DOUBLE_MAT4: columns = 4u; rows = 4u; break;
        case GL_DOUBLE_MAT2x3: columns = 2u; rows = 3u; break;
        case GL_DOUBLE_MAT2x4: columns = 2u; rows = 4u; break;
        case GL_DOUBLE_MAT3x2: columns = 3u; rows = 2u; break;
        case GL_DOUBLE_MAT3x4: columns = 3u; rows = 4u; break;
        case GL_DOUBLE_MAT4x2: columns = 4u; rows = 2u; break;
        case GL_DOUBLE_MAT4x3: columns = 4u; rows = 3u; break;
        default: return 0u;
    }
    return columns * (rows > 2u ? 2u : 1u);
}

GLuint mglVertexAttribLocationSpan(const SpirvResource *resource)
{
    if (!resource) return 0u;
    GLuint typeSpan = mglVertexAttribTypeLocationSpan(resource->gl_type);
    if (typeSpan == 0u) return 0u;
    GLuint arraySize = resource->gl_array_size > 0 ? (GLuint)resource->gl_array_size : 1u;
    if (arraySize > UINT32_MAX / typeSpan) return 0u;
    return typeSpan * arraySize;
}

static BOOL mglVertexAttribResourceCoversLocation(const SpirvResource *resource,
                                                   GLuint attribute)
{
    if (!resource || resource->location == 0xffffffffu) {
        return NO;
    }
    if (attribute == resource->location) return YES;
    if (attribute < resource->location) return NO;
    GLuint span = mglVertexAttribLocationSpan(resource);
    return span > 0u && (uint64_t)attribute < (uint64_t)resource->location + span
        ? YES : NO;
}


BOOL mglRendererProgramUsesVertexAttrib(Program *program, GLuint attribute)
{
    return mglRendererProgramVertexAttribResource(program, attribute) != NULL;
}

BOOL mglRendererUsesMetalVertexAttrib(Program *program, GLuint attribute, BOOL useCache)
{
    if (!mglRendererProgramUsesVertexAttrib(program, attribute)) return NO;
    const char *msl = program->spirv[_VERTEX_SHADER].msl_str;
    if (!msl) return YES;
    if (useCache && program->mslCacheValid)
        return (program->vertexAttribUsageMask & (1u << attribute)) != 0;
    char pattern[32];
    snprintf(pattern, sizeof(pattern), "[[attribute(%u)]]", attribute);
    return strstr(msl, pattern) != NULL;
}

SpirvResource *mglRendererProgramVertexAttribResource(Program *program, GLuint attribute)
{
    if (!program || attribute >= MAX_ATTRIBS) {
        return NULL;
    }

    SpirvResourceList *inputs =
        &program->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STAGE_INPUT];
    if (!inputs->list || inputs->count == 0) {
        return NULL;
    }

    for (GLuint i = 0; i < inputs->count; i++) {
        if (mglVertexAttribResourceCoversLocation(&inputs->list[i], attribute)) {
            return &inputs->list[i];
        }
    }

    return NULL;
}

BOOL mglRendererVertexAttribUsesCurrentValue(VertexArray *vao, GLuint attribute)
{
    return vao &&
           attribute < MAX_ATTRIBS &&
           (vao->enabled_attribs & (0x1u << attribute)) == 0u;
}
