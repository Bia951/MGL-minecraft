package org.mgl.metalfx.mixin;

import org.mgl.metalfx.SpatialUpscale;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

@Pseudo
@Mixin(targets = "net.irisshaders.iris.targets.RenderTargets", remap = false)
abstract class IrisRenderTargetsMixin {
    // Iris compares the version alone. Native and scaled targets each have
    // their own counter and can otherwise share a version while changing depth textures.
    @ModifyVariable(method = "resizeIfNeeded(ILcom/mojang/blaze3d/textures/GpuTexture;IILnet/irisshaders/iris/gl/texture/DepthBufferFormat;Lnet/irisshaders/iris/shaderpack/properties/PackDirectives;)Z",
        at = @At("HEAD"), argsOnly = true, ordinal = 0, require = 0)
    private int mgl$sceneDepthVersion(int version) {
        return SpatialUpscale.sceneOverride() == null ? version : ~version;
    }
}
