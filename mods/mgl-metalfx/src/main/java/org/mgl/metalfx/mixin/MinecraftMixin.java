package org.mgl.metalfx.mixin;

import com.mojang.blaze3d.pipeline.RenderTarget;
import net.minecraft.client.Minecraft;
import org.mgl.metalfx.SpatialUpscale;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Mixin(Minecraft.class)
abstract class MinecraftMixin {
    @Inject(method = "getMainRenderTarget", at = @At("HEAD"), cancellable = true)
    private void mgl$useSceneTarget(CallbackInfoReturnable<RenderTarget> callback) {
        RenderTarget scene = SpatialUpscale.sceneOverride();
        if (scene != null) callback.setReturnValue(scene);
    }
}
