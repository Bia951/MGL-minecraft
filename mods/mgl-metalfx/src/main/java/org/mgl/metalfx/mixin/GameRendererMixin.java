package org.mgl.metalfx.mixin;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import net.minecraft.client.DeltaTracker;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.GameRenderer;
import org.mgl.metalfx.SpatialUpscale;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(GameRenderer.class)
abstract class GameRendererMixin {
    @Shadow @Final private Minecraft minecraft;
    @Unique private final SpatialUpscale mgl$spatialUpscale = new SpatialUpscale();

    @WrapOperation(method = "render", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/GameRenderer;renderLevel(Lnet/minecraft/client/DeltaTracker;)V"))
    private void mgl$renderWorld(GameRenderer renderer, DeltaTracker delta, Operation<Void> original) {
        mgl$spatialUpscale.renderWorld(minecraft.getMainRenderTarget(), () -> original.call(renderer, delta));
    }

    @Inject(method = "close", at = @At("HEAD"))
    private void mgl$closeWorldTarget(CallbackInfo callback) {
        mgl$spatialUpscale.close();
    }
}
