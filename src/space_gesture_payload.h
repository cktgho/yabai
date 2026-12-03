#ifndef SPACE_GESTURE_PAYLOAD_H
#define SPACE_GESTURE_PAYLOAD_H

//
// Posts a synthesized dock swipe towards the next or previous space. A direction of 1 moves towards
// a higher Mission Control index, -1 towards a lower one.
//
bool space_gesture_swipe(int direction);

#endif
