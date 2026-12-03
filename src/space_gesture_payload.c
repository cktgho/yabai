#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma pack(push, 1)
typedef struct {
    uint32_t size;
    uint32_t type;
    uint32_t options;
    uint8_t  depth;
    uint8_t  reserved[3];
} space_hid_event;

typedef struct {
    space_hid_event base;
    int32_t  position_x;
    int32_t  position_y;
    int32_t  position_z;
    uint32_t swipe_mask;
    uint16_t gesture_motion;
    uint16_t gesture_flavor;
    int32_t  swipe_progress;
} space_hid_gesture;

typedef struct {
    space_hid_event base;
    int32_t velocity_x;
    int32_t velocity_y;
    int32_t velocity_z;
} space_hid_velocity;

typedef struct {
    uint64_t timestamp;
    uint64_t sender_id;
    uint32_t options;
    uint32_t attribute_length;
    uint32_t event_count;
} space_hid_queue;
#pragma pack(pop)

enum {
    space_event_dock_control = 30,
    space_event_gesture      = 29,
    space_hid_dock_swipe     = 23,
    space_hid_fluid_gesture  = 23,
    space_hid_velocity_type  = 9,
    space_gesture_horizontal = 1,
    space_gesture_dock       = 3,
    space_phase_began        = 1,
    space_phase_changed      = 2,
    space_phase_ended        = 4,
};

enum {
    space_field_event_type             = 55,
    space_field_gesture_hid_type       = 110,
    space_field_gesture_swipe_motion   = 123,
    space_field_gesture_swipe_progress = 124,
    space_field_gesture_position_x     = 125,
    space_field_gesture_velocity_x     = 129,
    space_field_gesture_phase          = 132,
    space_field_gesture_phase_alias    = 134,
    space_field_gesture_zoom_delta_y   = 138,
    space_field_source_timestamp       = 169,
    space_field_raw_iohid_payload      = 4205,
};

static int32_t space_fixed_16_16(double value)
{
    int32_t fixed = (int32_t)(value * 65536.0);
    if (fixed == 0 && value != 0.0) return value > 0.0 ? 1 : -1;
    return fixed;
}

//
// NOTE: macOS 27 validates the gesture against this queue record. Without it the event is accepted
// and silently dropped, which is what made `space --focus` a no-op. Only the terminal phase carries
// velocity, which is what commits the switch.
//
static uint8_t *space_gesture_create_payload(CGEventRef event, int phase, double sign, size_t *out_length)
{
    bool with_velocity = phase == space_phase_ended;
    size_t length = sizeof(space_hid_queue) + sizeof(space_hid_gesture);
    if (with_velocity) length += sizeof(space_hid_velocity);

    uint8_t *payload = calloc(1, length);
    if (!payload) return NULL;

    space_hid_queue *queue = (space_hid_queue *) payload;
    uint64_t timestamp = CGEventGetTimestamp(event);
    queue->timestamp = timestamp ? timestamp : mach_absolute_time();
    queue->event_count = with_velocity ? 2 : 1;

    space_hid_gesture *gesture = (space_hid_gesture *)(payload + sizeof(space_hid_queue));
    gesture->base.size = sizeof(space_hid_gesture);
    gesture->base.type = space_hid_fluid_gesture;
    gesture->base.options = (uint32_t)(phase << 24);
    gesture->position_x = space_fixed_16_16(0.1);
    gesture->gesture_motion = space_gesture_horizontal;
    gesture->gesture_flavor = space_gesture_dock;
    gesture->swipe_progress = space_fixed_16_16(sign * 0.000016);

    if (with_velocity) {
        space_hid_velocity *velocity = (space_hid_velocity *)(payload + sizeof(space_hid_queue) + sizeof(space_hid_gesture));
        velocity->base.size = sizeof(space_hid_velocity);
        velocity->base.type = space_hid_velocity_type;
        velocity->base.depth = 1;
        velocity->velocity_x = space_fixed_16_16(sign * 9999.0);
    }

    *out_length = length;
    return payload;
}

//
// NOTE: Field 4205 has no setter, so the payload is appended to the event's serialized form as a
// length-prefixed record and the result reparsed.
//
static CGEventRef space_gesture_augment(CGEventRef event, int phase, double sign)
{
    CFDataRef data = CGEventCreateData(kCFAllocatorDefault, event);
    if (!data) return NULL;

    const uint8_t *bytes = CFDataGetBytePtr(data);
    CFIndex length = CFDataGetLength(data);
    if (length < 4 || bytes[0] != 0 || bytes[1] != 0 || bytes[2] != 0 || bytes[3] != 2) {
        CFRelease(data);
        return NULL;
    }

    size_t payload_length = 0;
    uint8_t *payload = space_gesture_create_payload(event, phase, sign, &payload_length);
    if (!payload) {
        CFRelease(data);
        return NULL;
    }

    size_t new_length = (size_t) length + 4 + payload_length;
    uint8_t *new_bytes = malloc(new_length);
    if (!new_bytes) {
        free(payload);
        CFRelease(data);
        return NULL;
    }

    memcpy(new_bytes, bytes, length);
    new_bytes[length]     = (uint8_t)(payload_length >> 8);
    new_bytes[length + 1] = (uint8_t) payload_length;
    new_bytes[length + 2] = (uint8_t)(space_field_raw_iohid_payload >> 8);
    new_bytes[length + 3] = (uint8_t) space_field_raw_iohid_payload;
    memcpy(new_bytes + length + 4, payload, payload_length);

    free(payload);
    CFRelease(data);

    CFDataRef new_data = CFDataCreate(kCFAllocatorDefault, new_bytes, (CFIndex) new_length);
    free(new_bytes);
    if (!new_data) return NULL;

    CGEventRef result = CGEventCreateFromData(kCFAllocatorDefault, new_data);
    CFRelease(new_data);
    return result;
}

//
// NOTE: The posted sign is read through the natural scrolling preference on macOS 27, so which sign
// moves towards the next space depends on that setting.
//
static double space_gesture_sign(int direction)
{
    Boolean valid = false;
    Boolean natural = CFPreferencesGetAppBooleanValue(CFSTR("com.apple.swipescrolldirection"),
                                                      kCFPreferencesAnyApplication, &valid);

    double sign = direction > 0 ? -1.0 : 1.0;
    return (!valid || natural) ? sign : -sign;
}

static bool space_gesture_post_phase(int phase, double sign)
{
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return false;

    CGEventSetIntegerValueField(event, (CGEventField) space_field_event_type, space_event_dock_control);
    CGEventSetIntegerValueField(event, (CGEventField) space_field_gesture_hid_type, space_hid_dock_swipe);
    CGEventSetIntegerValueField(event, (CGEventField) space_field_gesture_phase, phase);
    CGEventSetIntegerValueField(event, (CGEventField) space_field_gesture_phase_alias, phase);
    CGEventSetIntegerValueField(event, (CGEventField) space_field_gesture_swipe_motion, space_gesture_horizontal);
    CGEventSetDoubleValueField(event,  (CGEventField) space_field_gesture_swipe_progress, sign * 0.000016);
    CGEventSetDoubleValueField(event,  (CGEventField) space_field_gesture_position_x, 0.1);
    CGEventSetDoubleValueField(event,  (CGEventField) space_field_gesture_zoom_delta_y, 3.0);
    CGEventSetDoubleValueField(event,  (CGEventField) space_field_source_timestamp, (double) mach_absolute_time());
    if (phase == space_phase_ended) {
        CGEventSetDoubleValueField(event, (CGEventField) space_field_gesture_velocity_x, sign * 9999.0);
    }

    CGEventRef augmented = space_gesture_augment(event, phase, sign);
    CFRelease(event);
    if (!augmented) return false;

    CGEventRef companion = CGEventCreate(NULL);
    if (!companion) {
        CFRelease(augmented);
        return false;
    }
    CGEventSetIntegerValueField(companion, (CGEventField) space_field_event_type, space_event_gesture);

    CGEventPost(kCGSessionEventTap, augmented);
    CGEventPost(kCGSessionEventTap, companion);

    CFRelease(augmented);
    CFRelease(companion);

    return true;
}

bool space_gesture_swipe(int direction)
{
    double sign = space_gesture_sign(direction);

    return space_gesture_post_phase(space_phase_began, sign)
        && space_gesture_post_phase(space_phase_changed, sign)
        && space_gesture_post_phase(space_phase_ended, sign);
}
#pragma clang diagnostic pop
