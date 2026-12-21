# CarPlay entitlement request: Jetpilot

Form: https://developer.apple.com/contact/carplay/. Sign in with the Apple
Developer account that owns the app, ideally as the Account Holder.
Paste the English text below. Answer honestly: the app is a companion
for an aftermarket driver-assistance device that the owner installed in their
own car.

## Fields

- **App name:** Jetpilot
- **Bundle ID:** com.tamchau.jetlink
- **CarPlay category:** Driving Task
- **On the App Store:** No. It is a private app, distributed through TestFlight / development builds.

## App description (paste)

Jetpilot is the iPhone companion for a comma 3/4 (openpilot), an aftermarket
driver-assistance device installed in the owner's car. The iPhone runs part
of the device's driving model on its Neural Engine and reports the device's
state.

On CarPlay, Jetpilot is a Driving Task app with two simple templates:

1. Drive (information template). This screen only shows status, read at a glance:
   - whether the device is engaged;
   - which model is active (the iPhone's model, or the device's own);
   - the steering state (active, or overridden by the driver);
   - the current cruise set speed.
   It also shows the speed limit, link medium, headroom, tire pressures and
   the result of the last speed command. Its three actions are −10, Limit
   (the current limit) and +10. A **Speed** button in the navigation bar
   opens the speed grid.
2. Speed (grid template). Eight buttons for common speeds (30 to 100 km/h).
   - A tap sends one request to the device to set its cruise speed.
   - The device decides whether to act on it: it ignores the request unless
     the system is engaged.
   - The driver stays in control. The car's own steering-wheel buttons, the
     brake and the accelerator always take precedence.

There is no text entry, video, or browsing. The templates are standard
CarPlay templates, with no custom drawing.

## If Apple asks follow-up questions

- Does it control the vehicle?
  - The buttons ask the device to change the cruise set speed. This is the
    same action as the steering-wheel speed buttons, and the device applies
    it the same way.
  - The device does not change steering, braking, or anything else from
    the phone.
- Who uses it? Only the developer's own car and its owner.
