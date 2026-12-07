package org.mgl.metalfx;

import com.mojang.blaze3d.opengl.GlTexture;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.logging.LogUtils;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Properties;
import net.fabricmc.loader.api.FabricLoader;
import org.lwjgl.glfw.GLFW;
import org.lwjgl.opengl.GL45;
import org.lwjgl.system.JNI;
import org.slf4j.Logger;

public final class SpatialUpscale {
    private static final int ABI_VERSION = 1;
    private static final int CAP_SPATIAL = 1;
    private static final int COLOR_PERCEPTUAL = 0;
    private static final Logger LOGGER = LogUtils.getLogger();

    // The getter mixin consults this on the render thread, within renderWorld only.
    private static SpatialUpscale active;

    private final double scale = readScale();
    private TextureTarget scene;
    private RenderTarget nativeTarget;
    private long upscaleFunction;
    private boolean checkedSupport;
    private boolean failed;
    private boolean reportSize;

    private static double readScale() {
        Path path = FabricLoader.getInstance().getConfigDir().resolve("mgl-metalfx.properties");
        if (!Files.exists(path)) return 1.0;
        try (var reader = Files.newBufferedReader(path)) {
            Properties config = new Properties();
            config.load(reader);
            String mode = config.getProperty("mode", "off").strip();
            if (mode.equals("off")) return 1.0;
            if (!mode.equals("spatial")) {
                throw new IllegalArgumentException("mode must be off or spatial");
            }
            double value = Double.parseDouble(config.getProperty("scale", "0.75").strip());
            if (!Double.isFinite(value) || value < 0.5 || value >= 1.0) {
                throw new IllegalArgumentException("spatial scale must be at least 0.5 and less than 1");
            }
            return value;
        } catch (IOException | IllegalArgumentException exception) {
            LOGGER.warn("MetalFX disabled because {} could not be read: {}", path, exception.getMessage());
            return 1.0;
        }
    }

    public static RenderTarget sceneOverride() {
        return active != null && RenderSystem.isOnRenderThread() ? active.scene : null;
    }

    public static RenderTarget nativeTargetDuringWorld() {
        return active != null && RenderSystem.isOnRenderThread() ? active.nativeTarget : null;
    }

    private boolean supportsSpatial() {
        if (!checkedSupport) {
            checkedSupport = true;
            long capabilities = GLFW.glfwGetProcAddress("mglFXGetCapabilities");
            long upscale = GLFW.glfwGetProcAddress("mglFXUpscaleSpatial");
            if (capabilities != 0 && upscale != 0 &&
                (JNI.invokeI(ABI_VERSION, capabilities) & CAP_SPATIAL) != 0) {
                upscaleFunction = upscale;
            } else {
                LOGGER.info("MetalFX spatial is unavailable on the current GL context");
            }
        }
        return upscaleFunction != 0;
    }

    public void renderWorld(RenderTarget output, Runnable render) {
        if (scale == 1.0 || failed || active != null ||
            !(output.getColorTexture() instanceof GlTexture outputColor) || !supportsSpatial()) {
            render.run();
            return;
        }

        int width = Math.max(1, (int) Math.round(output.width * scale));
        int height = Math.max(1, (int) Math.round(output.height * scale));
        if (width == output.width && height == output.height) {
            render.run();
            return;
        }
        if (scene == null) {
            scene = new TextureTarget("MGL MetalFX scene", width, height, true);
            reportSize = true;
        } else if (scene.width != width || scene.height != height) {
            scene.resize(width, height);
            reportSize = true;
        }

        RenderSystem.getDevice().createCommandEncoder().clearColorAndDepthTextures(
            scene.getColorTexture(), 0, scene.getDepthTexture(), 1.0);

        nativeTarget = output;
        active = this;
        try {
            render.run();
        } finally {
            active = null;
            nativeTarget = null;
        }

        int inputId = ((GlTexture) scene.getColorTexture()).glId();
        int status = JNI.invokeI(ABI_VERSION, inputId, outputColor.glId(), COLOR_PERCEPTUAL, upscaleFunction);
        if (status != 0) {
            LOGGER.warn("MetalFX spatial returned status {}. Using a linear blit for this frame and disabling MetalFX.", status);
            failed = true;
            blitFallback(inputId, outputColor.glId(), output);
        } else if (reportSize) {
            LOGGER.info("MetalFX spatial active: {}x{} scene -> {}x{} output", width, height, output.width, output.height);
            reportSize = false;
        }
    }

    private void blitFallback(int input, int output, RenderTarget nativeOutput) {
        int read = GL45.glCreateFramebuffers();
        int draw = GL45.glCreateFramebuffers();
        try {
            GL45.glNamedFramebufferTexture(read, GL45.GL_COLOR_ATTACHMENT0, input, 0);
            GL45.glNamedFramebufferTexture(draw, GL45.GL_COLOR_ATTACHMENT0, output, 0);
            GL45.glBlitNamedFramebuffer(read, draw, 0, 0, scene.width, scene.height,
                0, 0, nativeOutput.width, nativeOutput.height, GL45.GL_COLOR_BUFFER_BIT, GL45.GL_LINEAR);
        } finally {
            GL45.glDeleteFramebuffers(draw);
            GL45.glDeleteFramebuffers(read);
        }
    }

    public void close() {
        if (scene != null) {
            scene.destroyBuffers();
            scene = null;
        }
    }
}
