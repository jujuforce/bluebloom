// bazel test //tools/codectest:headset_bathys
// Exercise the real plugin file with synthetic GAIA replies. No Bluetooth transport or device state.

#import <Foundation/Foundation.h>
#import "HeadsetPluginDryRun.h"

static int gFailures;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

// Independent of the plugin's frame template. The GAIA length excludes the two-byte command ID.
static NSData *Frame(NSString *bodyHex) {
    NSData *body = [HeadsetCommand dataFromHex:bodyHex];
    uint8_t header[] = {0xff, 1, 1, (uint8_t)(body.length - 2), 0, 0x0a};
    NSMutableData *frame = [NSMutableData dataWithBytes:header length:sizeof header];
    [frame appendData:body];
    uint8_t checksum = 0;
    for (NSUInteger i = 0; i < frame.length; i++) checksum ^= ((const uint8_t *)frame.bytes)[i];
    [frame appendBytes:&checksum length:1];
    return frame;
}

static void CheckQuery(HeadsetControl *control, NSString *body) {
    HeadsetCommand *query = control.queryCommand;
    Check(control.onConnect == HeadsetControlOnConnectQuery && query.steps.count == 2 &&
          query.channel == 0 && !query.serviceUUID.length && [query.firstPayload isEqualToData:Frame(body)] &&
          query.steps.lastObject.kind == HeadsetStepExpect,
          [NSString stringWithFormat:@"%@ only queries %@ over SPP at connection", control.identifier, body]);
}

static void CheckValue(HeadsetControl *control, id value, NSString *writeBody, NSString *replyHex) {
    HeadsetCommand *write = [control writeCommandForValue:value error:NULL];
    HeadsetDryRunReplyResult *reply = [HeadsetPluginDryRun testReplyHex:replyHex forControl:control mode:HeadsetDryRunReplyModeQuery];
    Check([write.firstPayload isEqualToData:Frame(writeBody)] && reply.outcome == HeadsetDryRunReplyMatched &&
          [reply.decodedValue isEqual:value], [NSString stringWithFormat:@"%@ encodes and decodes %@", control.identifier, value]);
}

static void TestControls(HeadsetPlugin *plugin) {
    // Sample replies have no trailing checksum (flags 00). Outgoing frames always include one.
    HeadsetControl *mode = [plugin controlWithIdentifier:@"anc-mode"];
    Check(mode.kind == HeadsetControlKindChoice && mode.options.count == 2, @"ANC and transparency");
    CheckQuery(mode, @"50 07");
    CheckValue(mode, @"anc", @"50 06 01", @"FF 01 00 02 00 0A D0 07 00 01");
    CheckValue(mode, @"transparency", @"50 06 00", @"FF 01 00 02 00 0A D0 07 00 00");

    HeadsetControl *level = [plugin controlWithIdentifier:@"anc-level"];
    Check(level.kind == HeadsetControlKindChoice && level.options.count == 2 &&
          [level.refreshControls isEqualToArray:@[@"anc-mode"]], @"ANC strength refreshes the current mode");
    CheckQuery(level, @"50 09");
    CheckValue(level, @"silent", @"50 08 01", @"FF 01 00 02 00 0A D0 09 00 01");
    CheckValue(level, @"soft", @"50 08 02", @"FF 01 00 02 00 0A D0 09 00 02");

    HeadsetControl *logo = [plugin controlWithIdentifier:@"logo-led"];
    Check(logo.kind == HeadsetControlKindChoice && logo.options.count == 3, @"three logo brightness settings");
    CheckQuery(logo, @"02 87");
    CheckValue(logo, @"off", @"02 07 00", @"FF 01 00 02 00 0A 82 87 00 00");
    CheckValue(logo, @"dim", @"02 07 01", @"FF 01 00 02 00 0A 82 87 00 01");
    CheckValue(logo, @"bright", @"02 07 02", @"FF 01 00 02 00 0A 82 87 00 02");

    HeadsetControl *eq = [plugin controlWithIdentifier:@"user-eq"];
    Check(eq.kind == HeadsetControlKindToggle && eq.options.count == 2, @"custom EQ toggle");
    CheckQuery(eq, @"02 A0");
    CheckValue(eq, @"off", @"02 20 00", @"FF 01 00 02 00 0A 82 A0 00 00");
    CheckValue(eq, @"on", @"02 20 01", @"FF 01 00 02 00 0A 82 A0 00 01");

    HeadsetControl *reset = [plugin controlWithIdentifier:@"eq-reset-flat"];
    HeadsetCommand *action = reset.actionCommand;
    Check(reset.kind == HeadsetControlKindAction && reset.onConnect == HeadsetControlOnConnectNothing &&
          action.trigger == HeadsetCommandTriggerButton && action.steps.count == 10, @"band gain reset is manual");
    Check([reset.name containsString:@"5 band gains"] && [reset.confirm containsString:@"0 dB"] &&
          [reset.confirm containsString:@"filter"] && [reset.confirm containsString:@"global gain"],
          @"reset confirms that only the five band gains will be overwritten");
    for (int i = 1; i <= 5; i++) {
        NSString *identifier = [NSString stringWithFormat:@"eq-band-%d", i];
        HeadsetControl *band = [plugin controlWithIdentifier:identifier];
        Check([band.name isEqualToString:[NSString stringWithFormat:@"EQ Band %d", i]],
              [identifier stringByAppendingString:@" does not assume a fixed frequency or range"]);
        Check(band.kind == HeadsetControlKindSlider && band.minimum == -6 && band.maximum == 6 &&
              band.step == 0.1 && [band.unit isEqualToString:@"dB"],
              [identifier stringByAppendingString:@" covers -6 to +6 dB in 0.1 dB steps"]);
        CheckQuery(band, [NSString stringWithFormat:@"02 9A 01 %d2", i]);
        // Each tenth of a dB is exactly six signed wire units, including -0.8 and +1.6 dB.
        for (int tenths = -60; tenths <= 60; tenths++) {
            NSNumber *gain = @(tenths / 10.0);
            unsigned raw = (uint16_t)(tenths * 6);
            CheckValue(band, gain, [NSString stringWithFormat:@"02 1A 01 %d2 %02X %02X 01", i, raw >> 8, raw & 255],
                       [NSString stringWithFormat:@"FF 01 00 05 00 0A 82 9A 00 01 %d2 %02X %02X", i, raw >> 8, raw & 255]);
        }
        NSString *flat = [NSString stringWithFormat:@"02 1A 01 %d2 00 00 0%d", i, i == 5];
        Check(action.steps.count == 10 && [action.steps[2 * (i - 1)].payload isEqualToData:Frame(flat)] &&
              action.steps[2 * i - 1].kind == HeadsetStepExpect && [reset.refreshControls containsObject:identifier],
              [identifier stringByAppendingString:@" resets to zero and refreshes"]);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSData *data = argc == 2 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
        if (!data.length) {
            fprintf(stderr, "Expected the path of a readable focal-bathys.bbplugin\n");
            return 1;
        }
        HeadsetDryRunInspection *inspection = [HeadsetPluginDryRun inspectPluginData:data languages:@[@"en"] appVersion:@"1.2.0"];
        for (HeadsetDryRunDiagnostic *item in inspection.diagnostics) fprintf(stderr, "%s\n", item.message.UTF8String);
        HeadsetPlugin *plugin = inspection.plugin;
        Check(inspection.valid && !inspection.missingRequires.count && plugin.format == 3 &&
              [plugin.identifier isEqualToString:@"app.bluebloom.focal-bathys"], @"valid Bathys plugin for Blue Bloom 1.2.0");
        if (!plugin) return 1;
        Check([plugin matchesVendorID:nil productID:nil name:@"Focal Bathys MG"] &&
              [plugin matchesVendorID:nil productID:nil name:@"Bathys Mg"] &&
              [plugin matchesVendorID:nil productID:nil name:@"Bathys"] &&
              ![plugin matchesVendorID:nil productID:nil name:@"Other headphones"], @"matches Bathys and Bathys MG by name");
        Check(plugin.commands.count == 0 && plugin.controls.count == 10, @"ten controls and no automatic command scripts");
        TestControls(plugin);
        return gFailures ? 1 : 0;
    }
}
