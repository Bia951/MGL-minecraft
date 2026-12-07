package org.mgl.metalfx.mixin;

import com.mojang.blaze3d.pipeline.RenderTarget;
import org.mgl.metalfx.SpatialUpscale;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

@Pseudo
@Mixin(targets = "net.irisshaders.iris.pathways.colorspace.ColorSpaceFragmentConverter", remap = false)
abstract class IrisColorSpaceMixin {
    // Iris builds the converter during world rendering, then runs it after HUD composition.
    @ModifyVariable(method = "rebuildProgram(IILnet/irisshaders/iris/pathways/colorspace/ColorSpace;)V",
        at = @At("HEAD"), argsOnly = true, ordinal = 0, require = 0)
    private int mgl$nativeWidth(int width) {
        RenderTarget target = SpatialUpscale.nativeTargetDuringWorld();
        return target == null ? width : target.width;
    }

    @ModifyVariable(method = "rebuildProgram(IILnet/irisshaders/iris/pathways/colorspace/ColorSpace;)V",
        at = @At("HEAD"), argsOnly = true, ordinal = 1, require = 0)
    private int mgl$nativeHeight(int height) {
        RenderTarget target = SpatialUpscale.nativeTargetDuringWorld();
        return target == null ? height : target.height;
    }
}
