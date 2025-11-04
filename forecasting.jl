#  Copyright Notice
#  Based on previous work by Luigi S. Teola, Mohsen S. Aldaadi, Muhammad Adnan, and Gregor Verbič (2025). All Rights Reserved
#  Based on previous work done in MATLAB and AMPL by Shariq Riaz, Archie C. Chapman, and Gregor Verbič (2017) . All Rights Reserved.

#  Notice
#  2025. Adrian Freiburg. Derived from the MAST and Sienna frameworks developed by the University of Sydney and NREL teams. This work is shared for research and educational use.
#  Attribution appreciated, warranty non-existent, caffeine essential.

using PowerAnalytics
using CSV
using DataFrames
using Dates
using TimeSeries
using PowerSystems
using ArgParse
using JSON
using DataStructures

function load_config(config_path::String)
    if isfile(config_path)
        return JSON.parsefile(config_path)
    else
        println("Warning: Config file '$config_path' not found. try again :)")
        return 0
    end
end

function parse_commandline()
    s = ArgParseSettings()
    @add_arg_table! s begin
        "--config"
            help = "Path to the configuration JSON file"
            default = joinpath(@__DIR__, "config.json")
        "--verbose"
            help = "Enable verbose logging"
            action = :store_true
        "--output"
            help = "Output CSV file path for decision variables"
            default = joinpath(@__DIR__, "decision_variables.csv")
    end
    return parse_args(s)
end

args = parse_commandline()
config = load_config(args["config"])
date_dict = config["start_date"]

const OVERALL_INITIAL_TIMESTAMP = Dates.DateTime(
    date_dict["year"],
    date_dict["month"],
    date_dict["day"],
    0, 0
)

const DATA_POINT_RESOLUTION = Hour(1)
const HOURS_PER_DAY = 24
const TOTAL_DAYS_TO_PROCESS = config["simulation_length"] + div(config["rolling_horizon_hours"], 24)

const FORECAST_WINDOW_HORIZON_DURATION = Hour(config["rolling_horizon_hours"])
const FORECAST_WINDOW_START_INTERVAL   = Hour(config["simulation_interval"])


function read_and_create_daily_timearrays_dict(
    filepath::String,
    num_days_to_process::Int;
    raw_value_divisor::Float64 = 1.0,
    config_start_date::DateTime,
)
    if !isfile(filepath)
        error("Raw trace file not found: $(filepath)")
    end

    hour_symbols = [Symbol("$h") for h in 1:24]
    column_names_to_load = vcat([:Year, :Month, :Day], hour_symbols)

    df_raw = CSV.read(filepath, DataFrame; select=column_names_to_load)

    filter_start = Date(config_start_date)
    df_raw = filter(row -> Date(row.Year, row.Month, row.Day) >= filter_start, df_raw)

    df_raw = first(df_raw, num_days_to_process)

    daily_time_arrays_dict = Dict{DateTime, TimeSeries.TimeArray}()

    for r in 1:nrow(df_raw)
        row = df_raw[r, :]
        day_start = DateTime(row.Year, row.Month, row.Day, 0, 0)

        daily_values = [Float64(row[h_sym]) / raw_value_divisor for h_sym in hour_symbols]

        if length(daily_values) != 24
            @warn "Row $r in $(filepath) had $(length(daily_values)) values, skipping."
            continue
        end

        timestamps = range(day_start; step=Hour(1), length=24)
        daily_time_arrays_dict[day_start] = TimeArray(timestamps, daily_values)
    end

    if !haskey(daily_time_arrays_dict, config_start_date)
        error("Config start_date $(config_start_date) not found in $(filepath). Available range: $(minimum(keys(daily_time_arrays_dict))) → $(maximum(keys(daily_time_arrays_dict)))")
    end

    return daily_time_arrays_dict
end


function create_system_with_stitched_window_forecasts(sys::System, config::Dict)
    println("\n--- Starting Workflow: Create System with Stitched Window Forecasts ---\n")

    data_point_resolution = Hour(1)
    hours_per_day = 24
    total_days_to_process = TOTAL_DAYS_TO_PROCESS

    forecast_window_horizon_duration = Hour(config["rolling_horizon_hours"])  
    forecast_window_start_interval = Hour(config["simulation_interval"])     
    points_per_stitched_window = Int(forecast_window_horizon_duration / data_point_resolution)

    raw_traces_base_directory = "traces"
    raw_daily_data_cache = Dict{String, Dict{DateTime, TimeSeries.TimeArray}}()

    # Processing load components
    load_count = 0
    for load in get_components(PowerLoad, sys)
        load_name = get_name(load)

        if !haskey(get_ext(load), "demand_trace_name")
            @warn "Load $(load_name) missing 'demand_trace_name'. Skipping."
            continue
        end

        raw_trace_name = get_ext(load)["demand_trace_name"]
        if !(raw_trace_name isa AbstractString) || isempty(raw_trace_name)
            @warn "Load $(load_name) has invalid demand trace: $(raw_trace_name). Skipping."
            continue
        end

        filename_without_ext, _ = splitext(raw_trace_name)
        full_trace_filepath = joinpath(raw_traces_base_directory, "loads", filename_without_ext * ".csv")

        all_daily_tas_for_load = get!(raw_daily_data_cache, full_trace_filepath) do
            read_and_create_daily_timearrays_dict(
                full_trace_filepath,
                total_days_to_process;
                raw_value_divisor = 1.0,
                config_start_date = OVERALL_INITIAL_TIMESTAMP,
            )
        end
        if isempty(all_daily_tas_for_load)
            continue
        end

        stitched_forecast_windows = Dict{DateTime, TimeSeries.TimeArray}()
        for day_index in 0:(TOTAL_DAYS_TO_PROCESS - div(config["rolling_horizon_hours"], 24))
            window_start_datetime = OVERALL_INITIAL_TIMESTAMP + (day_index * forecast_window_start_interval)

            day1_data = get(all_daily_tas_for_load, window_start_datetime, nothing)
            day2_data = get(all_daily_tas_for_load, window_start_datetime + Dates.Day(1), nothing)

            if isnothing(day1_data) || isnothing(day2_data)
                @warn "Not enough subsequent daily data to form 48h window starting $(window_start_datetime) for $(load_name)."
                break
            end

            combined_values = vcat(TimeSeries.values(day1_data), TimeSeries.values(day2_data))
            weightage = get(get_ext(load), "demand_trace_weightage", 1.0)
            weightage = (isnothing(weightage) || weightage == 0.0) ? 1.0 : weightage
            combined_values_weighted = combined_values .* weightage

            window_timestamps = range(window_start_datetime; step=data_point_resolution, length=points_per_stitched_window)
            if length(combined_values) == points_per_stitched_window
                stitched_forecast_windows[window_start_datetime] = TimeArray(window_timestamps, combined_values_weighted)
            end
        end

        if !isempty(stitched_forecast_windows)
            ta = first(values(stitched_forecast_windows))
            load_forecast = Deterministic("max_active_power", stitched_forecast_windows)
            add_time_series!(sys, load, load_forecast)
            load_count += 1
        end
    end

    # --- Process renewable traces  ---
    renew_count = 0
    for gen in get_components(RenewableDispatch, sys)
        gen_name = get_name(gen)
        trace_type = get(get_ext(gen), "trace_type", "")
        if isempty(trace_type)
            @warn "Gen $(gen_name) missing trace_type."
            continue
        end

        trace_key_in_bus_ext = "$(trace_type)_trace_name"
        bus_component = get_bus(sys, get_name(get_bus(gen)))
        raw_trace_name_from_bus_ext = get(get_ext(bus_component), trace_key_in_bus_ext, "")
        if isempty(raw_trace_name_from_bus_ext)
            continue
        end

        trace_subdirectory = trace_type == "pv" ? "solar" : trace_type == "wind" ? "wind" : ""
        full_trace_filepath_gen = joinpath(raw_traces_base_directory, trace_subdirectory, splitext(raw_trace_name_from_bus_ext)[1] * ".csv")

        all_daily_tas_for_gen = get!(raw_daily_data_cache, full_trace_filepath_gen) do
            read_and_create_daily_timearrays_dict(
                full_trace_filepath_gen,
                total_days_to_process;
                raw_value_divisor = 1.0,
                config_start_date = OVERALL_INITIAL_TIMESTAMP,
            )
        end
        if isempty(all_daily_tas_for_gen)
            continue
        end

        stitched_forecast_windows_gen = Dict{DateTime, TimeSeries.TimeArray}()
        for day_index in 0:(total_days_to_process - div(config["rolling_horizon_hours"], 24))
            window_start_datetime = OVERALL_INITIAL_TIMESTAMP + (day_index * forecast_window_start_interval)

            day1 = get(all_daily_tas_for_gen, window_start_datetime, nothing)
            day2 = get(all_daily_tas_for_gen, window_start_datetime + Dates.Day(1), nothing)

            if isnothing(day1) || isnothing(day2)
                @warn "Not enough subsequent daily PU data to form 48h window starting $(window_start_datetime) for $(gen_name)."
                break
            end

            combined_mw_values = vcat(TimeSeries.values(day1), TimeSeries.values(day2))
            window_timestamps = range(window_start_datetime; step=data_point_resolution, length=points_per_stitched_window)

            if length(combined_mw_values) == points_per_stitched_window
                stitched_forecast_windows_gen[window_start_datetime] = TimeArray(window_timestamps, combined_mw_values)
            end
        end

        if !isempty(stitched_forecast_windows_gen)

            ta = first(values(stitched_forecast_windows_gen))
            gen_forecast = Deterministic("max_active_power", stitched_forecast_windows_gen)
            add_time_series!(sys, gen, gen_forecast)
            renew_count += 1

        end
    end

    println("\n--- Forecast stitching summary ---")
    println("Stitched forecasts for $load_count load(s).")
    println("Stitched forecasts for $renew_count renewable resource(s).\n")
    println(get_forecast_summary_table(sys))
    println("----------------------------------------------------\n")

    return sys
end



