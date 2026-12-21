import { stylusInteraction } from '@kit.Penkit';
import { BusinessError } from '@kit.BasicServicesKit';

export interface StylusBridgeStatus {
  doubleTapSubscribed: boolean;
  squeezeSubscribed: boolean;
  errorMessage: string;
}

/**
 * Separately manages M-Pencil doubleTap and squeeze subscriptions.
 * Physical tail button is NOT mapped here (no public third-party API found);
 * tail button probing is handled separately via ArkUI onKeyEvent.
 */
export class StylusEventBridge {
  private doubleTapHandler: ((event: stylusInteraction.DoubleTapEvent) => void) | undefined = undefined;
  private squeezeHandler: ((event: stylusInteraction.SqueezeEvent) => void) | undefined = undefined;

  subscribe(
    onDoubleTap: (timestamp: number) => void,
    onSqueeze: (timestamp: number) => void
  ): StylusBridgeStatus {
    let doubleTapSubscribed = false;
    let squeezeSubscribed = false;
    const errors: string[] = [];

    this.doubleTapHandler = (event: stylusInteraction.DoubleTapEvent) => {
      onDoubleTap(event.timestamp);
    };
    this.squeezeHandler = (event: stylusInteraction.SqueezeEvent) => {
      onSqueeze(event.timestamp);
    };

    try {
      stylusInteraction.on('doubleTap', this.doubleTapHandler);
      doubleTapSubscribed = true;
    } catch (err) {
      const bizErr = err as BusinessError;
      errors.push(`doubleTap err(${bizErr.code}): ${bizErr.message}`);
    }

    try {
      stylusInteraction.on('squeeze', this.squeezeHandler);
      squeezeSubscribed = true;
    } catch (err) {
      const bizErr = err as BusinessError;
      errors.push(`squeeze err(${bizErr.code}): ${bizErr.message}`);
    }

    return {
      doubleTapSubscribed,
      squeezeSubscribed,
      errorMessage: errors.join(' | ')
    };
  }

  unsubscribe(): void {
    try {
      if (this.doubleTapHandler !== undefined) {
        stylusInteraction.off('doubleTap', this.doubleTapHandler);
      }
    } catch {
      // Ignore cleanup errors.
    }
    try {
      if (this.squeezeHandler !== undefined) {
        stylusInteraction.off('squeeze', this.squeezeHandler);
      }
    } catch {
      // Ignore cleanup errors.
    }
    this.doubleTapHandler = undefined;
    this.squeezeHandler = undefined;
  }
}
