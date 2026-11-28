#include <gio/gio.h>

#include "my_application.h"

static void wait_for_previous_instance() {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (bus == nullptr) return;
  for (int i = 0; i < 50; i++) {
    g_autoptr(GVariant) res = g_dbus_connection_call_sync(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
        "NameHasOwner", g_variant_new("(s)", APPLICATION_ID),
        G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
    gboolean owned = FALSE;
    if (res != nullptr) g_variant_get(res, "(b)", &owned);
    if (!owned) break;
    g_usleep(100000);
  }
}

int main(int argc, char** argv) {
  // One launcher at a time: two would fight over the antd port and the same
  // settings and caches. "--new-instance" opens another one anyway;
  // "--wait-single-instance" waits briefly for the old process to exit.
  gboolean single_instance = TRUE;
  gboolean wait_instance = FALSE;
  for (int i = 1; i < argc; i++) {
    if (g_strcmp0(argv[i], "--new-instance") == 0) single_instance = FALSE;
    if (g_strcmp0(argv[i], "--wait-single-instance") == 0) wait_instance = TRUE;
  }
  if (single_instance && wait_instance) {
    wait_for_previous_instance();
  }
  g_autoptr(MyApplication) app = my_application_new(single_instance);
  return g_application_run(G_APPLICATION(app), argc, argv);
}
