// @vitest-environment happy-dom
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import * as React from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { assertDefined } from "$app/utils/assert";

import AffiliatesNew from "./New";

const post = vi.hoisted(() => vi.fn<(data: unknown) => void>());
vi.mock("@inertiajs/react", async () => {
  const React = await import("react");
  return {
    usePage: () => ({
      props: {
        affiliates_disabled_reason: null,
        products: ["Course", "Ebook"].map((name, index) => ({
          id: index + 1,
          name,
          enabled: false,
          fee_percent: null,
          referral_url: "",
          destination_url: null,
        })),
      },
    }),
    useForm: (initial: Record<string, unknown>) => {
      const [data, setData] = React.useState(initial);
      return {
        data,
        setData: (key: string, value: unknown) => setData((prev) => ({ ...prev, [key]: value })),
        post: () => post(data),
        processing: false,
        errors: {},
        setError: () => {},
        clearErrors: () => {},
      };
    },
  };
});
vi.mock("$app/components/LoggedInUser", () => ({
  useLoggedInUser: () => ({ policies: { direct_affiliate: { create: true } } }),
}));
vi.mock("$app/components/NavigationButton", () => ({
  NavigationButtonInertia: ({ children }: { children?: React.ReactNode }) => <a>{children}</a>,
}));

const productSwitch = (index: number) =>
  assertDefined(screen.getAllByRole("switch", { name: "Enable product" })[index]);
// The first commission field belongs to the "All products" row.
const productCommission = (index: number) =>
  assertDefined(screen.getAllByRole("textbox", { name: "Commission" })[index + 1]);

beforeEach(() => {
  vi.stubGlobal("Routes", new Proxy({}, { get: (_, name: string) => () => `/${name}` }));
  post.mockClear();
  render(<AffiliatesNew />);
  fireEvent.change(screen.getByRole("textbox", { name: "Email" }), { target: { value: "affiliate@example.com" } });
  fireEvent.click(screen.getByRole("switch", { name: "Enable all products" }));
  fireEvent.change(assertDefined(screen.getAllByRole("textbox", { name: "Commission" })[0]), {
    target: { value: "20" },
  });
});
afterEach(cleanup);

const submittedAffiliate = (applyToAllProducts: boolean, products: Record<string, unknown>[]) => ({
  affiliate: expect.objectContaining({
    apply_to_all_products: applyToAllProducts,
    products: products.map((product) => expect.objectContaining(product)),
  }),
});

describe("AffiliatesNew", () => {
  it("submits every product at the shared commission when no product is changed", () => {
    fireEvent.click(screen.getByRole("button", { name: "Add affiliate" }));

    expect(post).toHaveBeenCalledWith(
      submittedAffiliate(true, [
        { name: "Course", enabled: true, fee_percent: 20 },
        { name: "Ebook", enabled: true, fee_percent: 20 },
      ]),
    );
  });

  it("leaves out a product switched off after enabling all products", () => {
    fireEvent.click(productSwitch(1));
    fireEvent.click(screen.getByRole("button", { name: "Add affiliate" }));

    expect(post).toHaveBeenCalledWith(
      submittedAffiliate(false, [
        { name: "Course", enabled: true, fee_percent: 20 },
        { name: "Ebook", enabled: false },
      ]),
    );
  });

  it("keeps a product's own commission set after enabling all products", () => {
    fireEvent.change(productCommission(1), { target: { value: "5" } });
    fireEvent.click(screen.getByRole("button", { name: "Add affiliate" }));

    expect(post).toHaveBeenCalledWith(
      submittedAffiliate(false, [
        { name: "Course", enabled: true, fee_percent: 20 },
        { name: "Ebook", enabled: true, fee_percent: 5 },
      ]),
    );
  });
});
