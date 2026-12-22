import { uiMaterial } from '@kit.ArkUI';

/**
 * HarmonyOS API 26 native ImmersiveMaterial modifier with system-adaptive BlurStyle fallback.
 * Enables true specular edge highlights (lightEffect) and interactive touch luminance.
 */
export class NativeGlassModifier implements AttributeModifier<CommonAttribute> {
  private readonly material?: uiMaterial.Material;
  private readonly fallbackColor: ResourceColor;
  private readonly fallbackBlur: BlurStyle;

  constructor(material: uiMaterial.Material | undefined, fallbackColor: ResourceColor, fallbackBlur: BlurStyle) {
    this.material = material;
    this.fallbackColor = fallbackColor;
    this.fallbackBlur = fallbackBlur;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (this.material !== undefined) {
      instance.backgroundColor(Color.Transparent).systemMaterial(this.material);
      return;
    }
    instance
      .backgroundColor(this.fallbackColor)
      .backgroundBlurStyle(
        this.fallbackBlur,
        { policy: BlurStyleActivePolicy.FOLLOWS_WINDOW_ACTIVE_STATE },
        { disableSystemAdaptation: false }
      );
  }
}

export function isNativeImmersiveSupported(): boolean {
  try {
    return uiMaterial.isImmersiveMaterialSupported();
  } catch {
    return false;
  }
}

export function createImmersiveGlass(
  style: uiMaterial.ImmersiveStyle,
  materialColor: ResourceColor,
  lightColor: ResourceColor,
  interactive: boolean = true,
  applyShadow: boolean = true
): uiMaterial.Material | undefined {
  if (!isNativeImmersiveSupported()) {
    return undefined;
  }
  try {
    return new uiMaterial.ImmersiveMaterial({
      style: style,
      materialColor: materialColor,
      applyShadow: applyShadow,
      interactive: interactive,
      lightEffect: { color: lightColor }
    });
  } catch {
    return undefined;
  }
}
