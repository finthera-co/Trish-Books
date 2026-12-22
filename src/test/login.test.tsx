import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent, waitFor } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import Login from "@/pages/Login";

// ── Mocks ──

const mockSignIn = vi.fn();
const mockNavigate = vi.fn();
let mockAuthUser: { id: string } | null = null;

vi.mock("@/contexts/AuthContext", () => ({
  useAuth: () => ({ signIn: mockSignIn, user: mockAuthUser, loading: false }),
}));

vi.mock("react-router-dom", async (importOriginal) => {
  const actual = await importOriginal<typeof import("react-router-dom")>();
  return { ...actual, useNavigate: () => mockNavigate };
});

const mockToastError = vi.fn();
const mockToastSuccess = vi.fn();

vi.mock("sonner", () => ({
  toast: {
    error: (msg: string) => mockToastError(msg),
    success: (msg: string) => mockToastSuccess(msg),
    info: vi.fn(),
  },
}));

const mockResetPassword = vi.fn();

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    auth: { resetPasswordForEmail: (...args: unknown[]) => mockResetPassword(...args) },
  },
}));

// ── Helpers ──

const EMAIL_PLACEHOLDER = "you@company.com";
const PASSWORD_PLACEHOLDER = "Your password";

function renderLogin() {
  return render(
    <MemoryRouter>
      <Login />
    </MemoryRouter>
  );
}

function fillAndSubmit(email = "user@example.com", password = "secret123") {
  fireEvent.change(screen.getByPlaceholderText(EMAIL_PLACEHOLDER), { target: { value: email } });
  fireEvent.change(screen.getByPlaceholderText(PASSWORD_PLACEHOLDER), { target: { value: password } });
  fireEvent.submit(screen.getByRole("button", { name: /^sign in$/i }));
}

// ── Tests ──

describe("Login page", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockAuthUser = null;
  });

  describe("Rendering", () => {
    it("shows the email and password inputs", () => {
      renderLogin();
      expect(screen.getByLabelText("Email")).toHaveAttribute("placeholder", EMAIL_PLACEHOLDER);
      expect(screen.getByLabelText("Password")).toHaveAttribute("placeholder", PASSWORD_PLACEHOLDER);
    });

    it("shows the submit button", () => {
      renderLogin();
      expect(screen.getByRole("button", { name: /^sign in$/i })).toHaveAttribute("type", "submit");
    });

    it("shows a link to the signup page", () => {
      renderLogin();
      expect(screen.getByRole("link", { name: /create an account/i })).toHaveAttribute("href", "/signup");
    });
  });

  describe("Password visibility toggle", () => {
    it("starts with password hidden", () => {
      renderLogin();
      expect(screen.getByPlaceholderText(PASSWORD_PLACEHOLDER)).toHaveAttribute("type", "password");
    });

    it("reveals password when the toggle is clicked", () => {
      renderLogin();
      fireEvent.click(screen.getByRole("button", { name: "Show password" }));
      expect(screen.getByPlaceholderText(PASSWORD_PLACEHOLDER)).toHaveAttribute("type", "text");
    });

    it("hides password again on second click", () => {
      renderLogin();
      fireEvent.click(screen.getByRole("button", { name: "Show password" }));
      fireEvent.click(screen.getByRole("button", { name: "Hide password" }));
      expect(screen.getByPlaceholderText(PASSWORD_PLACEHOLDER)).toHaveAttribute("type", "password");
    });
  });

  describe("Successful login", () => {
    it("calls signIn with the entered credentials", async () => {
      mockSignIn.mockResolvedValueOnce({ error: null });
      renderLogin();
      fillAndSubmit("user@example.com", "secret123");

      await waitFor(() => {
        expect(mockSignIn).toHaveBeenCalledWith("user@example.com", "secret123");
      });
    });

    it("shows a success toast and navigates to /home", async () => {
      mockSignIn.mockResolvedValueOnce({ error: null });
      renderLogin();
      fillAndSubmit();

      await waitFor(() => {
        expect(mockToastSuccess).toHaveBeenCalledWith("Welcome back!");
        expect(mockNavigate).toHaveBeenCalledWith("/home");
      });
    });
  });

  describe("Failed login", () => {
    it("shows an error toast when signIn returns an error", async () => {
      mockSignIn.mockResolvedValueOnce({ error: new Error("Invalid credentials") });
      renderLogin();
      fillAndSubmit("wrong@example.com", "wrongpassword");

      await waitFor(() => {
        expect(mockToastError).toHaveBeenCalledWith("Invalid credentials");
      });
      expect(mockNavigate).not.toHaveBeenCalled();
    });
  });

  describe("Loading state", () => {
    it("disables the submit button while signing in", async () => {
      // Keep the promise pending so loading stays true
      let resolve!: (v: { error: null }) => void;
      mockSignIn.mockReturnValueOnce(new Promise((r) => (resolve = r)));
      renderLogin();
      fillAndSubmit();

      await waitFor(() => {
        expect(screen.getByRole("button", { name: /signing in/i })).toBeDisabled();
      });

      resolve({ error: null });
    });
  });

  describe("Forgot password", () => {
    it("asks for the email first when the field is empty", () => {
      renderLogin();
      fireEvent.click(screen.getByRole("button", { name: /forgot password/i }));
      expect(mockToastError).toHaveBeenCalledWith(expect.stringMatching(/enter your email/i));
      expect(mockResetPassword).not.toHaveBeenCalled();
    });

    it("sends a reset link to the lower-cased email", async () => {
      mockResetPassword.mockResolvedValueOnce({ error: null });
      renderLogin();
      fireEvent.change(screen.getByPlaceholderText(EMAIL_PLACEHOLDER), {
        target: { value: "  User@Example.com " },
      });
      fireEvent.click(screen.getByRole("button", { name: /forgot password/i }));

      await waitFor(() => {
        expect(mockResetPassword).toHaveBeenCalledWith(
          "user@example.com",
          expect.objectContaining({ redirectTo: expect.stringMatching(/\/reset-password$/) })
        );
        expect(mockToastSuccess).toHaveBeenCalledWith(expect.stringMatching(/reset link/i));
      });
    });
  });

  it("redirects a signed-in user straight to /home", () => {
    mockAuthUser = { id: "user-1" };
    render(
      <MemoryRouter initialEntries={["/login"]}>
        <Login />
      </MemoryRouter>
    );
    expect(screen.queryByPlaceholderText(EMAIL_PLACEHOLDER)).not.toBeInTheDocument();
  });
});
