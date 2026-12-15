/*
 * Michael Larson on 1/6/2022
 *
 * mgl_context.m
 * GLFW
 *
 */

#import <QuartzCore/QuartzCore.h>

#include "MGLContext.h"
#include "internal.h"

#include <dlfcn.h>
#include "MGLRenderer.h"

// Apple's GL headers, which GLFW includes, stop before GL 4.6
#ifndef GL_CONTEXT_FLAG_NO_ERROR_BIT
#define GL_CONTEXT_FLAG_NO_ERROR_BIT 0x00000008
#endif

#include <unistd.h>
#include <math.h>

#define GL_BGRA                           0x80E1
#define GL_UNSIGNED_INT_8_8_8_8_REV       0x8367
#define GL_DEPTH_COMPONENT                0x1902
#define GL_FLOAT                          0x1406
#ifndef GL_STENCIL_INDEX8
#define GL_STENCIL_INDEX8                 0x8D48
#endif
#ifndef GL_UNSIGNED_BYTE
#define GL_UNSIGNED_BYTE                  0x1401
#endif


GLMContext createGLMContext(GLenum format, GLenum type,
                        GLenum depth_format, GLenum depth_type,
                        GLenum stencil_format, GLenum stencil_type);
GLMContext createGLMContextProfile(GLenum format, GLenum type,
                                   GLenum depth_format, GLenum depth_type,
                                   GLenum stencil_format, GLenum stencil_type,
                                   GLMContext share, GLbitfield profile);

void MGLsetCurrentContext(GLMContext ctx);
void MGLswapBuffers(GLMContext ctx);
void MGLsetSwapInterval(GLMContext ctx, int interval);
void MGLset(GLMContext ctx, GLenum param, GLuint value);

// MGLset's options, as MGLContext.h has them
#define MGL_ACCUM_BITS     0x10001
#define MGL_SINGLE_BUFFER  0x10002
#define MGL_WINDOW_SAMPLES 0x10003

static void makeContextCurrentMGL(_GLFWwindow* window)
{
    @autoreleasepool {

    if (window)
    {
        MGLsetCurrentContext(window->context.mgl.ctx);

        _glfwPlatformSetTls(&_glfw.contextSlot, window);
    }
    else
    {
        // Just so we have jump tables. One is made and kept: a new one each
        // time was never freed, and GLFW does this on every window it destroys.
        static GLMContext placeholder = NULL;

        if (placeholder == NULL)
            placeholder = createGLMContext(0, 0, 0, 0, 0, 0);

        MGLsetCurrentContext(placeholder);

        _glfwPlatformSetTls(&_glfw.contextSlot, NULL);
    }

    } // autoreleasepool
}

static void swapBuffersMGL(_GLFWwindow* window)
{
    @autoreleasepool {

    // Metal only paces a layer the system is showing, and a window that is
    // hidden or on another space is not, so the frame is paced here instead.
    // Measuring from the last present means this adds nothing when Metal
    // already did the waiting.
    if (window->context.mgl.interval > 0)
    {
        double framerate = 60.0;

        if (@available(macOS 12.0, *))
        {
            NSScreen *screen = ((NSWindow *) window->ns.object).screen;
            NSInteger screen_rate = screen ? screen.maximumFramesPerSecond : 0;

            if (screen_rate > 0)
                framerate = (double) screen_rate;
        }

        const double period = window->context.mgl.interval / framerate;
        const uint64_t frequency = _glfwPlatformGetTimerFrequency();
        const double now = _glfwPlatformGetTimerValue() / (double) frequency;
        double due = window->context.mgl.last_swap;

        // a deadline rather than a delay, so sleeping a little long once does
        // not push every later frame out with it
        if (due <= 0.0 || due + period < now)
            due = now;
        else if (now < due)
            usleep((useconds_t) ((due - now) * 1e6));

        window->context.mgl.last_swap = due + period;
    }

    MGLswapBuffers(window->context.mgl.ctx);

    } // autoreleasepool
}

static void swapIntervalMGL(int interval)
{
    _GLFWwindow* window = _glfwPlatformGetTls(&_glfw.contextSlot);

    if (window == NULL)
        return;

    window->context.mgl.interval = interval;
    MGLsetSwapInterval(window->context.mgl.ctx, interval);
}

static int extensionSupportedMGL(const char* extension)
{
    // There are no MGL extensions
    return GLFW_FALSE;
}

static GLFWglproc getProcAddressMGL(const char* procname)
{
    GLFWproc symbol;

    assert(_glfw.mgl.handle);

    symbol = _glfwPlatformGetModuleSymbol(_glfw.mgl.handle, procname);

    // NULL is the right answer for a function MGL does not have. Loaders ask
    // for every extension entry point they know about and expect to be told no;
    // asserting here killed the process instead.
    if (symbol == NULL && getenv("MGL_DEBUG_CONTEXT"))
        fprintf(stderr, "MGLCTX: no entry point for %s\n", procname);

    return symbol;
}

static void destroyContextMGL(_GLFWwindow* window)
{
    @autoreleasepool {

    if (window->context.mgl.ctx)
        destroyGLMContext(window->context.mgl.ctx);

    // the reference this file took when it made the renderer; the context
    // gave back its own
    [window->context.mgl.renderer release];

    window->context.mgl.ctx = NULL;
    window->context.mgl.renderer = nil;

    } // autoreleasepool
}


//////////////////////////////////////////////////////////////////////////
//////                       GLFW internal API                      //////
//////////////////////////////////////////////////////////////////////////

// The size MooGL draws a window of width x height at: smaller under
// MGL_RENDER_SCALE, for a context it was turned on for
//
void _glfwScaleFramebufferSizeMGL(_GLFWwindow* window, int* width, int* height)
{
    if (window->context.mgl.ctx && _glfw.mgl.ScaleFramebufferSize)
        _glfw.mgl.ScaleFramebufferSize(window->context.mgl.ctx, width, height);
}

// Initialize OpenGL support
//
GLFWbool _glfwInitMGL(void)
{
    if (_glfw.mgl.handle)
        return GLFW_TRUE;

    // the copy this library is linked against; a second copy found by name
    // would have its own current context
    Dl_info info;

    if (dladdr((const void *)createGLMContext, &info) && info.dli_fname)
        _glfw.mgl.handle = dlopen(info.dli_fname, RTLD_LAZY | RTLD_LOCAL);

    if (_glfw.mgl.handle == NULL)
        _glfw.mgl.handle = _glfwPlatformLoadModule("libmgl.dylib");

    if (_glfw.mgl.handle == NULL)
    {
        _glfwInputError(GLFW_API_UNAVAILABLE,
                        "MGL: Failed to locate libmgl.dylib");
        return GLFW_FALSE;
    }

    // not linked by name: a MooGL without MGL_RENDER_SCALE leaves them NULL
    _glfw.mgl.EnableRenderScale = (float (*)(GLMContext))
        dlsym(_glfw.mgl.handle, "MGLenableRenderScale");
    _glfw.mgl.ScaleFramebufferSize = (void (*)(GLMContext, int*, int*))
        dlsym(_glfw.mgl.handle, "MGLscaleFramebufferSize");

    return GLFW_TRUE;
}

// Terminate OpenGL support
//
void _glfwTerminateMGL(void)
{
}

// Create the OpenGL context
//
GLFWbool _glfwCreateContextMGL(_GLFWwindow* window,
                                const _GLFWctxconfig* ctxconfig,
                                const _GLFWfbconfig* fbconfig)
{
    const GLFWbool es = ctxconfig->client == GLFW_OPENGL_ES_API;

    // every ES request from 2.0 to 3.1 gets 3.1
    if (es && (ctxconfig->major < 2 || ctxconfig->major > 3 || (ctxconfig->major == 3 && ctxconfig->minor > 1)))
    {
        _glfwInputError(GLFW_VERSION_UNAVAILABLE,
                        "MGL: OpenGL ES %i.%i is not available; MGL makes ES 2.0 to 3.1",
                        ctxconfig->major, ctxconfig->minor);
        return GLFW_FALSE;
    }

    // every request up to 4.6 gets 4.6
    if (!es && (ctxconfig->major > 4 || (ctxconfig->major == 4 && ctxconfig->minor > 6)))
    {
        _glfwInputError(GLFW_VERSION_UNAVAILABLE,
                        "MGL: OpenGL %i.%i is newer than MGL's 4.6",
                        ctxconfig->major, ctxconfig->minor);
        return GLFW_FALSE;
    }

    if (fbconfig->stereo)
    {
        _glfwInputError(GLFW_FORMAT_UNAVAILABLE, "MGL: Stereo rendering is not supported");
        return GLFW_FALSE;
    }

    const GLFWbool stencil = fbconfig->stencilBits > 0;

    // a core context only when asked for one; a program that names no
    // profile, and does not ask for forward compatibility, may use the old calls
    const GLFWbool compat = ctxconfig->profile == GLFW_OPENGL_COMPAT_PROFILE ||
                            (ctxconfig->profile != GLFW_OPENGL_CORE_PROFILE && !ctxconfig->forward);

    window->context.mgl.ctx = createGLMContextProfile(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                                      GL_DEPTH_COMPONENT, GL_FLOAT,
                                                      stencil ? GL_STENCIL_INDEX8 : 0,
                                                      stencil ? GL_UNSIGNED_BYTE : 0,
                                                      ctxconfig->share ? ctxconfig->share->context.mgl.ctx : NULL,
                                                      es ? 0x4 /* ES */ :
                                                      compat ? 0x2 /* compatibility */ : 0x1 /* core */);
    assert(window->context.mgl.ctx);

    if (ctxconfig->noerror || ctxconfig->debug)
        MGLsetContextFlags(window->context.mgl.ctx, (ctxconfig->noerror ? GL_CONTEXT_FLAG_NO_ERROR_BIT : 0) |
                                                    (ctxconfig->debug ? GL_CONTEXT_FLAG_DEBUG_BIT : 0));

    MGLset(window->context.mgl.ctx, MGL_SINGLE_BUFFER, !fbconfig->doublebuffer);
    MGLset(window->context.mgl.ctx, MGL_ACCUM_BITS, fbconfig->accumRedBits > 0 || fbconfig->accumGreenBits > 0 ||
                                                    fbconfig->accumBlueBits > 0 || fbconfig->accumAlphaBits > 0);
    MGLset(window->context.mgl.ctx, MGL_WINDOW_SAMPLES, fbconfig->samples > 0 ? (GLuint)fbconfig->samples : 0);

    if (window->context.mgl.ctx == nil)
    {
        _glfwInputError(GLFW_VERSION_UNAVAILABLE,
                        "MGL: Failed to create MGL context");
        return GLFW_FALSE;
    }

    // must be a setter: without a layer-backed view the CAMetalLayer below
    // is never composited and the window just stays black
    [window->ns.view setWantsLayer:YES];

    // MGL renders at Retina scale only for a view that asks, as NSGL does
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [window->ns.view setWantsBestResolutionOpenGLSurface:window->ns.scaleFramebuffer];
#pragma clang diagnostic pop

    // GLFW reports the framebuffer's size through MGLscaleFramebufferSize, so
    // MooGL may draw the window smaller under MGL_RENDER_SCALE
    if (_glfw.mgl.EnableRenderScale)
        _glfw.mgl.EnableRenderScale(window->context.mgl.ctx);

    MGLRenderer *renderer = [[MGLRenderer alloc] init];
    assert(renderer);

    window->context.mgl.renderer = renderer;

    [window->context.mgl.renderer createMGLRendererAndBindToContext: window->context.mgl.ctx view: window->ns.view];

    //[window->context.mgl.object setView: window->ns.view];

    // the size taken as the window was made, before it had a context
    _glfwGetFramebufferSizeCocoa(window, &window->ns.fbWidth, &window->ns.fbHeight);

    if (getenv("MGL_DEBUG_CONTEXT"))
        fprintf(stderr, "MGLCTX: _glfwCreateContextMGL ran, ctx=%p renderer=%p view=%p\n",
                (void *)window->context.mgl.ctx, (__bridge void *)renderer,
                (__bridge void *)window->ns.view);

    window->context.makeCurrent = makeContextCurrentMGL;
    window->context.swapBuffers = swapBuffersMGL;
    window->context.swapInterval = swapIntervalMGL;
    window->context.extensionSupported = extensionSupportedMGL;
    window->context.getProcAddress = getProcAddressMGL;
    window->context.destroy = destroyContextMGL;

    return GLFW_TRUE;
}


//////////////////////////////////////////////////////////////////////////
//////                        GLFW native API                       //////
//////////////////////////////////////////////////////////////////////////

GLFWAPI void * glfwGetMGLContext(GLFWwindow* handle)
{
    _GLFWwindow* window = (_GLFWwindow*) handle;
    _GLFW_REQUIRE_INIT_OR_RETURN(nil);

    if (_glfw.platform.platformID != GLFW_PLATFORM_COCOA)
    {
        _glfwInputError(GLFW_PLATFORM_UNAVAILABLE,
                        "MGL: Platform not initialized");
        return nil;
    }

    if (window->context.source != GLFW_NATIVE_CONTEXT_API)
    {
        _glfwInputError(GLFW_NO_WINDOW_CONTEXT, NULL);
        return nil;
    }

    return window->context.mgl.ctx;
}

