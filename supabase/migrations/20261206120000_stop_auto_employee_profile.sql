-- The Payroll & HR module and the /me employee portal were removed from the
-- app on 2026-12-06. Stop creating an employees row for every new user.
--
-- Only the trigger is dropped. The function public.ensure_employee_profile()
-- and every employees/payroll/attendance/leave table and row are kept, so
-- this is reversible:
--   CREATE TRIGGER trg_ensure_employee_profile AFTER INSERT ON public.users
--     FOR EACH ROW EXECUTE FUNCTION public.ensure_employee_profile();
--
-- Checked before dropping: every function that reads public.employees or
-- get_user_employee_id() belongs to the removed HR module, so no live path
-- relies on a user having an employee row.

DROP TRIGGER IF EXISTS trg_ensure_employee_profile ON public.users;
