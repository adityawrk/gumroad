// @vitest-environment happy-dom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { getPagedCustomers } from "$app/data/customers";
import { ResponseError } from "$app/utils/request";

const query = {
  page: 1,
  query: null,
  sort: null,
  products: [],
  variants: [],
  excludedProducts: [],
  excludedVariants: [],
  minimumAmount: null,
  maximumAmount: null,
  createdAfter: null,
  createdBefore: null,
  country: null,
  activeCustomersOnly: false,
  failurePendingOnly: false,
  minimumLicenseUses: null,
};

describe("getPagedCustomers", () => {
  const customersPagedPath = vi.fn((_params: Record<string, unknown>) => "/customers/paged");
  beforeEach(() => vi.stubGlobal("Routes", { customers_paged_path: customersPagedPath }));
  afterEach(() => vi.unstubAllGlobals());

  it("sends the dates as days, so the server reads them in the seller's timezone", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response("{}")));

    // The date field gives midnight on the browser's clock.
    await getPagedCustomers({ ...query, createdAfter: new Date(2026, 11, 9), createdBefore: new Date(2026, 11, 10) })
      .response;

    expect(customersPagedPath).toHaveBeenLastCalledWith(
      expect.objectContaining({ created_after: "2026-12-09", created_before: "2026-12-10" }),
    );
  });

  it("rejects a failed search instead of returning its error body as customers", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn().mockResolvedValue(
        new Response(JSON.stringify({ success: false, error: "search failed" }), {
          status: 400,
          headers: { "content-type": "application/json" },
        }),
      ),
    );

    await expect(getPagedCustomers(query).response).rejects.toBeInstanceOf(ResponseError);
  });
});
