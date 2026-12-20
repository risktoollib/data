install.packages(c("arrow","rvest","readxl","remotes"))
# arrow::write_ipc_file writes Feather V2 (the Arrow IPC file format), which R arrow,
# pandas/pyarrow and polars all read. The legacy feather package writes V1, which
# polars cannot read and pyarrow has deprecated, so it is not used here.
remotes::install_github("risktoollib/RTL")
library(tidyverse)
library(tidyquant)
library(rvest)
library(readxl)
library(arrow)
library(RTL)

# FRED data comes from the keyed API (api.stlouisfed.org), not tq_get(get = "economic.data").
# tq_get calls quantmod::getSymbols.FRED, which scrapes the keyless fredgraph.csv endpoint
# and ignores any api.key; FRED now blocks that endpoint (403 / reset connection), and
# tq_get hides the failure by dropping the symbol with a warning. get_fred() returns the
# same columns as tq_get (symbol, date, price; FRED's "." missing marker becomes NA) and
# stops on any failed series so partial data is never written.
fred_key <- Sys.getenv("FRED_API_KEY")
if (!nzchar(fred_key)) {
  stop("FRED_API_KEY is not set. Get a free key at https://fredaccount.stlouisfed.org/apikeys ",
       "and add it as the FRED_API_KEY repo secret (CI) or to ~/.Renviron (local).")
}

fred_series <- function(symbol, from, to, key, attempts = 3) {
  url <- paste0("https://api.stlouisfed.org/fred/series/observations?file_type=json",
                "&series_id=", utils::URLencode(symbol, reserved = TRUE),
                "&observation_start=", as.Date(from), "&observation_end=", as.Date(to),
                "&api_key=", key)
  for (i in seq_len(attempts)) {
    res <- tryCatch(curl::curl_fetch_memory(url), error = function(e) e)
    status <- if (inherits(res, "error")) NA_integer_ else res$status_code
    # Retry network errors and 5xx/429 only; other 4xx (bad id, bad key) will not fix themselves.
    if (!is.na(status) && !(status >= 500 || status == 429)) break
    if (i < attempts) Sys.sleep(2^i + stats::runif(1))
  }
  # The URL carries the key, so errors name the series and status, never the URL.
  if (is.na(status)) {
    stop("FRED request for ", symbol, " failed after ", attempts, " attempts: ",
         conditionMessage(res))
  }
  body <- jsonlite::fromJSON(rawToChar(res$content))
  if (status != 200) {
    stop("FRED returned HTTP ", status, " for ", symbol, ": ",
         if (!is.null(body$error_message)) body$error_message else "no message")
  }
  obs <- body$observations
  if (length(obs) == 0 || nrow(obs) == 0) {
    stop("FRED returned no observations for ", symbol, " between ", from, " and ", to, ".")
  }
  tibble::tibble(symbol = symbol,
                 date = as.Date(obs$date),
                 price = suppressWarnings(as.numeric(dplyr::na_if(obs$value, "."))))
}

get_fred <- function(symbols, from, to = Sys.Date()) {
  purrr::map(symbols, fred_series, from = from, to = to, key = fred_key) %>%
    dplyr::bind_rows()
}
                 
# STOCKS
tick <- c("XLE", "XOM","QQQ","SPY","GLD","TLT","COW","EEM")
prices <- tick %>%
  tidyquant::tq_get(get = "stock.prices", from = "2005-01-01") %>%
  stats::na.omit()

stocks <- list(prices = prices %>%
                 dplyr::transmute(date, series = symbol, value = close),
               returns = prices %>%
                 dplyr::group_by(symbol) %>%
                 dplyr::transmute(date,
                                  series = symbol,
                                  value = log(adjusted) - log(dplyr::lag(adjusted))) %>%
                 tidyr::drop_na())

jsonlite::write_json(stocks, "stocks.json", pretty = TRUE)

sp400_desc <- tidyquant::tq_index("SP400") #%>% dplyr::filter(!stringr::str_detect(symbol,"BRK.B|BF.B"))

sp400_prices <- tidyquant::tq_get(sort(sp400_desc$symbol),
                                  #sort(grep(sp400_desc$symbol,pattern = "BRK.B|BF.B|DD", value = TRUE, invert = TRUE)),
                                  get  = "stock.prices",
                                  from = "2015-01-01",
                                  to = Sys.Date()) %>%
  stats::na.omit() %>%
  dplyr::group_by(symbol) %>%
  dplyr::select(symbol, date, close = adjusted) %>%
  tidyquant::tq_transmute(select = close, mutate_fun = to.monthly, indexAt = "lastof") %>%
  dplyr::select(date,series = symbol, value = close)

sp400_joined <- sp400_prices %>%
  dplyr::left_join(sp400_desc %>% dplyr::select(symbol, weight, sector),
                   by = join_by(series == symbol)) %>%
  dplyr::mutate(ret = log(value / dplyr::lag(value))) %>%
  stats::na.omit()

arrow::write_ipc_file(sp400_desc,"sp400_desc.feather")
arrow::write_ipc_file(sp400_prices,"sp400_prices.feather")
arrow::write_ipc_file(sp400_joined,"sp400_joined.feather")
# CSV companion for the Python (pandas) reader: pd.read_feather needs pyarrow,
# whose Arrow C++ runtime collides with R arrow at render teardown (segfault).
# pandas reads .csv.gz without pyarrow. See fin450 visualization/regression chapters.
readr::write_csv(sp400_desc, "sp400_desc.csv.gz")
readr::write_csv(sp400_prices, "sp400_prices.csv.gz")
readr::write_csv(sp400_joined, "sp400_joined.csv.gz")

# POWER
url = "https://www.ercot.com/misapp/GetReports.do?reportTypeId=13060&reportTitle=Historical%20DAM%20Load%20Zone%20and%20Hub%20Prices&showHTMLView=&mimicKey"
urls <- rvest::read_html(url) %>%
  rvest::html_elements("body > form > table") %>%
  rvest::html_elements("a") %>%
  rvest::html_attr("href") %>%
  paste0("https://www.ercot.com",.)

for (i in 1:length(urls)) {

  url <- urls[i]
  destfile <- paste0("ercot.zip")
  curl::curl_download(url, destfile)
  utils::unzip(destfile)
  ff <- list.files(pattern = "rpt",)
  if (i == 1) {
    ercot <- lapply(readxl::excel_sheets(ff), read_excel, path = ff) %>% do.call(rbind, .)
  } else {
    tmp <- lapply(readxl::excel_sheets(ff), read_excel, path = ff) %>% do.call(rbind, .)
    ercot <- rbind(ercot, tmp)
  }
  file.remove(ff)
  file.remove(destfile)
}

ercot <- ercot %>%
  dplyr::as_tibble(.name_repair = "universal") %>%
  dplyr::mutate(Delivery.Date = as.Date(Delivery.Date, "%m/%d/%Y"),
                Date = lubridate::as_datetime(paste(Delivery.Date, lubridate::hm(Hour.Ending)))) %>%
  dplyr::select(Date, everything())
arrow::write_ipc_file(ercot,"ercot.feather")
readr::write_csv(ercot, "ercot.csv.gz")

## Regressions
reg1 <- dplyr::tibble(x = 1:100, y = x + x^2 + x^5)
reg2 <- dplyr::tibble(x = seq(from =0,4*pi,,100),
                      y = 2 * sin(2 * x) + x * 0.75)
reg3 <- tidyquant::tq_get(x = c("ICLN","XLE"), get = "stock.prices",
                          from = lubridate::rollback(Sys.Date() - months(120)), to = lubridate::rollback(Sys.Date())) %>%
  dplyr::transmute(date, series = symbol, value = adjusted) %>%
  dplyr::group_by(series) %>%
  dplyr::mutate(value = log(value/dplyr::lag(value))) %>%
  tidyr::drop_na() %>%
  dplyr::select(date, series, value) 

  #tidyr::pivot_wider(names_from = series,values_from = value)
arrow::write_ipc_file(reg1,"reg1.feather")
arrow::write_ipc_file(reg2,"reg2.feather")
arrow::write_ipc_file(reg3,"reg3.feather")

## multivariates

fromDate <- "2014-01-01"
tick <- c("CVX", "SPY")

df.stock <- tick %>%
  tidyquant::tq_get(get = "stock.prices", from = fromDate) %>%
  dplyr::select(date, series = symbol, value = adjusted) %>% 
  tidyr::pivot_wider(names_from = series, values_from = value)

df.oil <- RTL::dfwide %>% 
  dplyr::select(date, NG01, CL01, HO01, RB01) %>% 
  dplyr::filter(date >= fromDate)

df_long <- dplyr::inner_join(df.stock, df.oil, by = c("date")) %>%
  stats::na.omit() %>% 
  dplyr::mutate(CX = (2/3 * RB01 + 1/3 * HO01) * 42 - CL01) %>%
  tidyr::pivot_longer(-date, names_to = "symbol", values_to = "value") %>%
  dplyr::group_by(symbol) %>%
  dplyr::mutate(value = log(value / dplyr::lag(value))) %>%
  stats::na.omit()

arrow::write_ipc_file(df_long,"cvx.feather")
readr::write_csv(df_long, "cvx.csv.gz") # Python reader companion (see sp400_joined note)

## nonlin reg IR

tickers <- c("DGS3MO", "DGS6MO", "DGS1", "DGS2", "DGS5", 
             "DGS10", "DGS20", "DGS30")

yields <- tickers %>%
  get_fred(from = "2023-01-01") %>%
  stats::na.omit()

maturity_map <- c("DGS3MO" = 0.25, "DGS6MO" = 0.5, "DGS1" = 1, 
                  "DGS2" = 2, "DGS5" = 5, "DGS10" = 10, 
                  "DGS20" = 20, "DGS30" = 30)

df_yields <- yields %>%
  dplyr::mutate(maturity = maturity_map[symbol]) %>%
  dplyr::select(date, maturity, yield = price) %>%
  dplyr::filter(date == max(date))

arrow::write_ipc_file(df_yields,"usd_cmt_yc.feather")
readr::write_csv(df_yields, "usd_cmt_yc.csv.gz") # Python reader companion (see sp400_joined note)

## CMT

series = c("DGS1MO","DGS3MO","DGS6MO","DGS1","DGS2","DGS3","DGS5","DGS7","DGS10","DGS20","DGS30")

x <- get_fred(series, from = "2005-01-01") %>%
  dplyr::group_by(symbol) %>% 
  dplyr::mutate(ret = price - dplyr::lag(price),
                symbol = dplyr::case_when(
                  stringr::str_detect(string = symbol, pattern = "MO") == TRUE ~ paste0("ir",round(readr::parse_number(symbol) / 12, 2)),
                  TRUE ~ paste0("ir",readr::parse_number(symbol)))) %>% 
  stats::na.omit()

arrow::write_ipc_file(x,"usd_cmt.feather") 


# parsing exercises
quantmod::getSymbols('MSFT', src = 'yahoo')
microsoft <- MSFT %>% timetk::tk_tbl(preserve_index = TRUE, rename_index = "date")
arrow::write_ipc_file(microsoft,"microsoft.feather")

quantmod::getSymbols('AAPL', src = 'yahoo')
apple <- AAPL %>% timetk::tk_tbl(preserve_index = TRUE, rename_index = "date")
arrow::write_ipc_file(apple,"apple.feather")

quantmod::getSymbols('CVX', src = 'yahoo')
chevron <- CVX %>% timetk::tk_tbl(preserve_index = TRUE, rename_index = "date")
arrow::write_ipc_file(chevron,"chevron.feather")

quantmod::getSymbols('CAT', src = 'yahoo')
caterpillar <- CAT %>% timetk::tk_tbl(preserve_index = TRUE, rename_index = "date")
arrow::write_ipc_file(caterpillar,"caterpillar.feather")


# unemployment
unemployment <- get_fred(c("AKURN","CAURN","NJURN"), from = "2002-01-01") %>%
  dplyr::transmute(date,
                   state = case_when(symbol == "NJURN" ~ "NewJersey",
                                     symbol == "AKURN" ~ "Alaska",
                                     symbol == "CAURN" ~ "California"),
                   rate = price/100) %>%
  dplyr::filter(date != dplyr::last(date)) %>%
  dplyr::group_by(state)
arrow::write_ipc_file(unemployment,"unemployment.feather")

# correlation

correlation <- tidyquant::tq_get(c("IYR","SPY") ,get = "stock.prices",from = "2015-01-01", to = Sys.Date()) %>%
  dplyr::select(date, series = symbol, value = adjusted) %>%
  dplyr::mutate(series = stringr::str_replace_all(series,c("IYR" = "RealEstate", "SPY" = "sp500" )))
arrow::write_ipc_file(correlation,"correlation.feather")

# FIN 452
# One feather per chapter of ~/fin452. Each chapter reads its file from
# https://github.com/risktoollib/data/raw/master/<file>.feather and filters the
# window it needs, so a render never calls Yahoo. A ticker added to a chapter
# must be added to that chapter's vector here.

# trading-process.qmd -- marks the SPY put from VIX1Y (1-year SPX implied vol) and the
# 1-year Treasury (FRED DGS1, in percent) over a fixed 2020 window
tradeprocess <- dplyr::bind_rows(
  tidyquant::tq_get(x = c("SPY", "IYJ", "^VIX1Y"),
                    get = "stock.prices",
                    to = Sys.Date()) %>%
    dplyr::select(symbol, date, close, adjusted) %>%
    dplyr::mutate(symbol = dplyr::if_else(symbol == "^VIX1Y", "VIX1Y", symbol)),
  get_fred("DGS1", from = "2010-01-01") %>%
    dplyr::transmute(symbol, date, close = price, adjusted = price)
) %>%
  tidyr::drop_na(close)
arrow::write_ipc_file(tradeprocess,"tradeprocess.feather")

# clustering.qmd -- iShares sectors (from 2010), SPDR sectors + SPY and
# international ETFs (from 2008)
clustering_tick <- c("IVV", "IYF", "IYM", "IYW", "IYE", "IYJ", "IYK", "IDU", "IYZ", "IYR",
                     "XLF", "XLK", "XLE", "XLY", "XLP", "XLV", "XLI", "XLU", "XLB", "XLRE",
                     "SPY",
                     "EFA", "EEM", "IEFA", "VEA", "VXUS", "VWO")
clustering <- tidyquant::tq_get(clustering_tick, get = "stock.prices",
                                from = "2008-01-01", to = Sys.Date()) %>%
  dplyr::select(symbol, date, adjusted)
arrow::write_ipc_file(clustering, "clustering.feather")

# quant-trading.qmd -- full OHLC: the chapter adjusts it with quantmod::adjustOHLC()
quanttrading <- dplyr::bind_rows(
  tidyquant::tq_get("SPY", get = "stock.prices", from = "2000-01-01", to = Sys.Date()),
  tidyquant::tq_get("^GSPC", get = "stock.prices", from = "1950-01-01", to = Sys.Date())
)
arrow::write_ipc_file(quanttrading, "quanttrading.feather")

# dynamic-port-rebalancing.qmd -- C is rebalance_portfolio()'s default ticker
rebalancing <- tidyquant::tq_get(c("NVDA", "XOM", "AMZN", "WM", "C"), get = "stock.prices",
                                 from = "2015-01-01", to = Sys.Date()) %>%
  dplyr::select(symbol, date, adjusted)
arrow::write_ipc_file(rebalancing, "rebalancing.feather")

# fast-and-frugal.qmd -- fixed window; BRK.B kept as in the chapter (Yahoo returns
# nothing under that symbol)
fastfrugal <- tidyquant::tq_get(c("AAPL", "MSFT", "JNJ", "XOM", "TSLA", "BRK.B", "NVDA",
                                  "WMT", "PG", "META"),
                                from = "2019-01-01", to = "2023-12-31")
arrow::write_ipc_file(fastfrugal, "fastfrugal.feather")

# bonds
tick <- c("AAA10Y", "BAA10Y")
bonds <- tick %>%
  get_fred(from = "1986-01-01") %>%
  dplyr::mutate(symbol = dplyr::case_when(symbol == "AAA10Y" ~ "AAA",
                                          symbol == "BAA10Y" ~ "BAA")) %>% 
  dplyr::group_by(symbol) %>% 
  tidyr::drop_na() %>% 
  dplyr::mutate(change = price - dplyr::lag(price)) %>% 
  stats::na.omit() %>% 
  dplyr::select(-price) %>% 
  tidyr::pivot_wider(names_from = symbol, values_from = change) 
arrow::write_ipc_file(bonds,"bonds.feather")


# lpg eia data set

#lpg <- RTLedu::lpgMonthly

# lpgMonthly <- RTL::eia2tidy_all(tickers = tibble::tribble(~ticker, ~name,
#                                                           "PET.MLPEXUS2.M", "Exports",
#                                                           "PET.MLPFPUS2.M","Production",
#                                                           "PET.MLPIMUS2.M", "Imports"),
#                                 key = EIAkey, long = TRUE) %>%
#   dplyr::filter(date >= "1992-01-01") %>%
#   dplyr::arrange(date)
# 
# lpgQuarterly <- lpgMonthly %>%
#   tsibble::as_tsibble(key = series, index = date) %>%
#   tsibble::group_by_key(series) %>%
#   tsibble::index_by(freq = tsibble::yearquarter(date)) %>%
#   dplyr::summarise(value = mean(value)) %>%
#   dplyr::mutate(freq = lubridate::rollback(as.Date(freq) + months(3,abbreviate = TRUE))) %>%
#   dplyr::rename(date = freq) %>%
#   dplyr::ungroup() %>%
#   dplyr::as_tibble()

#arrow::write_ipc_file(lpg,"lpgMonthly.feather")

# swap pricing

# futs <- RTL::getPrices(
#   feed = "CME_NymexFuturesFinal_EOD",
#   contracts = c("CL 2026 06","CL 2026 07", "CL 2026 08", "CL 2026 09"),
#   from = Sys.Date() - months(2),
#   iuser = zema[[1]],
#   ipassword = zema[[2]]
# )
# arrow::write_ipc_file(futs,"futs.feather")
