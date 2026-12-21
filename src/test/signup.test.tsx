import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent, waitFor } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import Signup from "@/pages/Signup";

// /signup is an application form, not account creation: it inserts a row into
// signup_requests and a Super Admin approves it later. No password, no auth call.

// ── Mocks ──

const mockToastError = vi.fn();
const mockToastSuccess = vi.fn();

vi.mock("sonner", () => ({
  toast: { error: (msg: string) => mockToastError(msg), success: (msg: string) => mockToastSuccess(msg) },
}));

const mockInsert = vi.fn();
const mockFrom = vi.fn((_table: string) => ({ insert: (row: unknown) => mockInsert(row) }));
const mockSignUp = vi.fn();

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    from: (table: string) => mockFrom(table),
    auth: { signUp: (...args: unknown[]) => mockSignUp(...args) },
  },
}));

// ── Helpers ──

function renderSignup(path = "/signup") {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <Signup />
    </MemoryRouter>
  );
}

// Textbox order on the page: first name, last name, company, email, phone, message.
function fillForm({
  firstName = "Jane",
  lastName = "Doe",
  company = "Acme Inc",
  email = "jane@acme.com",
  phone = "",
  teamSize = "",
} = {}) {
  const boxes = screen.getAllByRole("textbox");
  fireEvent.change(boxes[0], { target: { value: firstName } });
  fireEvent.change(boxes[1], { target: { value: lastName } });
  fireEvent.change(screen.getByPlaceholderText("Ceylon Robotics (Pvt) Ltd"), { target: { value: company } });
  fireEvent.change(screen.getByPlaceholderText("you@company.lk"), { target: { value: email } });
  if (phone) fireEvent.change(screen.getByPlaceholderText("+94 77 000 0000"), { target: { value: phone } });
  if (teamSize) fireEvent.change(screen.getByRole("combobox"), { target: { value: teamSize } });
}

const submit = () => fireEvent.submit(screen.getByRole("button", { name: /request account/i }));

// ── Tests ──

describe("Signup (request access) page", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockInsert.mockResolvedValue({ error: null });
  });

  describe("Rendering", () => {
    it("shows the application fields and no password field", () => {
      const { container } = renderSignup();
      for (const label of ["First name", "Last name", "Company name", "Work email", "Phone", "Team size"]) {
        expect(screen.getByText(label)).toBeInTheDocument();
      }
      expect(container.querySelector('input[type="password"]')).toBeNull();
    });

    it("shows the request account button", () => {
      renderSignup();
      expect(screen.getByRole("button", { name: /request account/i })).toHaveAttribute("type", "submit");
    });

    it("shows a link back to login", () => {
      renderSignup();
      expect(screen.getByRole("link", { name: /sign in/i })).toHaveAttribute("href", "/login");
    });

    it("prefills the note for the invoicing trial offer", () => {
      renderSignup("/signup?offer=invoicing");
      expect(screen.getByRole("heading", { name: /start your free trial/i })).toBeInTheDocument();
      expect(screen.getAllByRole("textbox").at(-1)).toHaveValue(
        "Free trial — Trish Books invoicing (LKR 1,500 / month)"
      );
    });
  });

  describe("Successful request", () => {
    it("inserts a signup_requests row and creates no auth user", async () => {
      renderSignup();
      fillForm({ firstName: " Jane ", email: "Jane@Acme.com", phone: "+94 77 123 4567", teamSize: "2-5" });
      submit();

      await waitFor(() => expect(mockInsert).toHaveBeenCalledTimes(1));
      expect(mockFrom).toHaveBeenCalledWith("signup_requests");
      expect(mockInsert).toHaveBeenCalledWith({
        company_name: "Acme Inc",
        first_name: "Jane",
        last_name: "Doe",
        email: "jane@acme.com",
        phone: "+94 77 123 4567",
        team_size: "2-5",
        message: null,
        country: "Sri Lanka",
      });
      expect(mockSignUp).not.toHaveBeenCalled();
    });

    it("shows the confirmation screen with the applicant's email", async () => {
      renderSignup();
      fillForm({ email: "jane@acme.com" });
      submit();

      expect(await screen.findByRole("heading", { name: /request received/i })).toBeInTheDocument();
      expect(screen.getByText("jane@acme.com")).toBeInTheDocument();
    });
  });

  describe("Validation", () => {
    it("shows field errors and does not insert when required fields are blank", async () => {
      renderSignup();
      fillForm({ firstName: "   ", company: "   " });
      submit();

      expect(await screen.findByText("Enter your first name")).toBeInTheDocument();
      expect(screen.getByText("Enter your company name")).toBeInTheDocument();
      expect(mockInsert).not.toHaveBeenCalled();
    });

    it("rejects a phone number with letters", async () => {
      renderSignup();
      fillForm({ phone: "call me" });
      submit();

      expect(await screen.findByText(/phone number can only contain/i)).toBeInTheDocument();
      expect(mockInsert).not.toHaveBeenCalled();
    });
  });

  describe("Failed request", () => {
    it("explains a duplicate pending request instead of showing the constraint", async () => {
      mockInsert.mockResolvedValueOnce({ error: { code: "23505", message: "duplicate key value" } });
      renderSignup();
      fillForm();
      submit();

      await waitFor(() => {
        expect(mockToastError).toHaveBeenCalledWith(expect.stringMatching(/already have a request/i));
      });
      expect(screen.queryByRole("heading", { name: /request received/i })).not.toBeInTheDocument();
    });

    it("shows the error message for any other failure", async () => {
      mockInsert.mockResolvedValueOnce({ error: { code: "42501", message: "permission denied" } });
      renderSignup();
      fillForm();
      submit();

      await waitFor(() => expect(mockToastError).toHaveBeenCalledWith("permission denied"));
      expect(screen.queryByRole("heading", { name: /request received/i })).not.toBeInTheDocument();
    });
  });

  describe("Loading state", () => {
    it("disables the button and shows loading text while submitting", async () => {
      let resolve!: (v: { error: null }) => void;
      mockInsert.mockReturnValueOnce(new Promise((r) => (resolve = r)));
      renderSignup();
      fillForm();
      submit();

      await waitFor(() => {
        expect(screen.getByRole("button", { name: /sending request/i })).toBeDisabled();
      });

      resolve({ error: null });
    });
  });
});
