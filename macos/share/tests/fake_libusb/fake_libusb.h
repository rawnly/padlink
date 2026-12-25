#ifndef PADLINK_FAKE_LIBUSB_CONTROL_H
#define PADLINK_FAKE_LIBUSB_CONTROL_H

void fake_libusb_reset(void);
/* -1 leaves cancellation pending until the test invokes the callback itself. */
void fake_libusb_set_cancel_delay_ms(int delay_ms);
int fake_libusb_close_calls(void);
int fake_libusb_release_interface_calls(void);
int fake_libusb_cancel_calls(void);
int fake_libusb_free_transfer_calls(void);
void *fake_libusb_last_closed_handle(void);
int fake_libusb_join_cancel_threads(void);

#endif
