#  Notice
#  2025. Adrian Freiburg. Derived from the Sienna framework developed by the  NREL team. This work is shared for research and educational use.
#  Attribution appreciated, warranty non-existent, caffeine essential.


using PowerSimulations
using PowerAnalytics
using PowerAnalytics: get_generation_data, make_fuel_dictionary, categorize_data, combine_categories
using PowerGraphics
using PowerSystems
using DataFrames
using Glob
using Printf
using StorageSystemsSimulations
using ArgParse
using JSON
using Dates
using Plots
using Measures
using Logging
Plots.reset_defaults()
gr()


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


function find_latest_dir(path_prefix::String)
    parent_dir = dirname(path_prefix)
    base_name = basename(path_prefix)

    if !isdir(parent_dir)
        @error "Parent directory '$parent_dir' not found."
        return nothing
    end

    latest_dir = nothing
    highest_index = -1

    regex = Regex("^$(base_name)_(\\d+)\$")

    for entry in readdir(parent_dir)
        entry_path = joinpath(parent_dir, entry)
        if !isdir(entry_path)
            continue
        end

        current_index = -1
        if entry == base_name
            current_index = 0
        else
            match_result = match(regex, entry)
            if match_result !== nothing
                # Parse safely
                index_val = tryparse(Int, match_result.captures[1])
                if index_val !== nothing
                    current_index = index_val
                end
            end
        end

        if current_index > highest_index
            highest_index = current_index
            latest_dir = entry_path
        end
    end

    if latest_dir === nothing
        @warn "No directory found for base '$base_name' in '$parent_dir'."
    end

    return latest_dir
end


function custom_stack_plot(result;
    sys_file::String = "",
    total_cost = nothing,
    save_path::Union{Nothing,String} = nothing, 
    )

    gen = get_generation_data(result)                           
    sys = PowerAnalytics.PSI.get_system(result)
    sys === nothing && error("No System on results. Call set_system!(results, system) first.")

    cat  = make_fuel_dictionary(sys)
    fuel = categorize_data(gen.data, cat; curtailment=true, slacks=false)

    desired = ["Coal", "NG-CT", "PV", "Wind", "Curtailment"]
    present = [c for c in desired if haskey(fuel, c)]
    fuel_agg = combine_categories(fuel; names=present)         
    t = gen.time


    load     = get_load_data(result)          
    load_agg = combine_categories(load.data)  

    total_load = zeros(Float64, length(load.time))

    _sum_non_time(df::DataFrame) = begin
        if nrow(df) == 0 || ncol(df) == 0
            return zeros(Float64, 0)
        end
        time_col = (:Time in names(df)) ? :Time : names(df)[1]
        vals = select(df, Not(time_col))              
        if ncol(vals) == 0
            return zeros(Float64, nrow(df))
        end
        M = Matrix{Float64}(coalesce.(vals, 0.0))     
        vec(sum(M; dims=2))                        
    end

    if load_agg !== nothing && nrow(load_agg) > 0 && ncol(load_agg) > 1
        v = _sum_non_time(load_agg)
        total_load[1:min(end, length(v))] .= v[1:min(end, length(v))]
    else
        for (_, df) in load.data
            v = _sum_non_time(df)
            if !isempty(v)
                total_load[1:min(end, length(v))] .+= v[1:min(end, length(v))]
            end
        end
    end

    peak_idx    = argmax(total_load)
    min_idx     = argmin(total_load)
    peak_demand = total_load[peak_idx]     
    min_demand  = total_load[min_idx]      
    peak_time   = load.time[peak_idx]
    min_time    = load.time[min_idx]


    println("\n=== Peak Demand Summary ===")
    @printf("Peak load: %.2f MW at %s\n", peak_demand, string(peak_time))
    @printf("Min  load: %.2f MW at %s\n",  min_demand,  string(min_time))
    println("\n")

    _col(df::DataFrame, name::AbstractString) =
        hasproperty(df, Symbol(name)) ? Vector(df[!, Symbol(name)]) : zeros(length(t))

    coal        = _col(fuel_agg, "Coal")
    gas         = _col(fuel_agg, "NG-CT")
    solar       = _col(fuel_agg, "PV")
    wind        = _col(fuel_agg, "Wind")
    curtailment = _col(fuel_agg, "Curtailment")

    discharge_vars = try
        read_realized_variables(result, ["ActivePowerOutVariable__EnergyReservoirStorage"])
    catch
        Dict{String,Any}()
    end
    charge_vars = try
        read_realized_variables(result, ["ActivePowerInVariable__EnergyReservoirStorage"])
    catch
        Dict{String,Any}()
    end

    discharge = haskey(discharge_vars, "ActivePowerOutVariable__EnergyReservoirStorage") ?
        vec(sum(Matrix(discharge_vars["ActivePowerOutVariable__EnergyReservoirStorage"][:, 2:end]); dims=2)) :
        zeros(length(t))

    charge_neg = haskey(charge_vars, "ActivePowerInVariable__EnergyReservoirStorage") ?
        -vec(sum(Matrix(charge_vars["ActivePowerInVariable__EnergyReservoirStorage"][:, 2:end]); dims=2)) :
        zeros(length(t))

            
    has_coal    = any(coal  .!= 0)
    has_gas     = any(gas   .!= 0)
    has_wind    = any(wind  .!= 0)
    has_solar   = any(solar .!= 0)
    has_curt    = any(curtailment .> 1e-6)     
    has_storage = any(discharge .> 1e-6)       

    Y      = Any[]
    labels = String[]
    colors = Symbol[]
    draw_charge = false  

    if has_coal && has_wind && has_solar && has_gas && has_storage
        Y      = [coal wind solar gas discharge]
        labels = ["Coal" "Wind" "Solar" "Gas" "Storage (discharge)"]
        colors = [:black :steelblue3 :gold :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_wind && has_solar && has_gas
        Y      = [coal wind solar gas]
        labels = ["Coal" "Wind" "Solar" "Gas"]
        colors = [:black :steelblue3 :gold :cyan]

    elseif has_coal && has_wind && has_solar && has_storage
        Y      = [coal wind solar discharge]
        labels = ["Coal" "Wind" "Solar" "Storage (discharge)"]
        colors = [:black :steelblue3 :gold :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_wind && has_solar
        Y      = [coal wind solar]
        labels = ["Coal" "Wind" "Solar"]
        colors = [:black :steelblue3 :gold]

    elseif has_coal && has_wind && has_gas && has_storage
        Y      = [coal wind gas discharge]
        labels = ["Coal" "Wind" "Gas" "Storage (discharge)"]
        colors = [:black :steelblue3 :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_wind && has_gas
        Y      = [coal wind gas]
        labels = ["Coal" "Wind" "Gas"]
        colors = [:black :steelblue3 :cyan]

    elseif has_coal && has_solar && has_gas && has_storage
        Y      = [coal solar gas discharge]
        labels = ["Coal" "Solar" "Gas" "Storage (discharge)"]
        colors = [:black :gold :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_solar && has_gas
        Y      = [coal solar gas]
        labels = ["Coal" "Solar" "Gas"]
        colors = [:black :gold :cyan]

    elseif has_wind && has_solar && has_gas && has_storage
        Y      = [wind solar gas discharge]
        labels = ["Wind" "Solar" "Gas" "Storage (discharge)"]
        colors = [:steelblue3 :gold :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_wind && has_solar && has_gas
        Y      = [wind solar gas]
        labels = ["Wind" "Solar" "Gas"]
        colors = [:steelblue3 :gold :cyan]

    elseif has_coal && has_wind && has_storage
        Y      = [coal wind discharge]
        labels = ["Coal" "Wind" "Storage (discharge)"]
        colors = [:black :steelblue3 :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_wind
        Y      = [coal wind]
        labels = ["Coal" "Wind"]
        colors = [:black :steelblue3]

    elseif has_coal && has_solar && has_storage
        Y      = [coal solar discharge]
        labels = ["Coal" "Solar" "Storage (discharge)"]
        colors = [:black :gold :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_solar
        Y      = [coal solar]
        labels = ["Coal" "Solar"]
        colors = [:black :gold]

    elseif has_coal && has_gas && has_storage
        Y      = [coal gas discharge]
        labels = ["Coal" "Gas" "Storage (discharge)"]
        colors = [:black :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_coal && has_gas
        Y      = [coal gas]
        labels = ["Coal" "Gas"]
        colors = [:black :cyan]

    elseif has_wind && has_solar && has_storage
        Y      = [wind solar discharge]
        labels = ["Wind" "Solar" "Storage (discharge)"]
        colors = [:steelblue3 :gold :mediumaquamarine]
        draw_charge = true

    elseif has_wind && has_solar
        Y      = [wind solar]
        labels = ["Wind" "Solar"]
        colors = [:steelblue3 :gold]

    elseif has_wind && has_gas && has_storage
        Y      = [wind gas discharge]
        labels = ["Wind" "Gas" "Storage (discharge)"]
        colors = [:steelblue3 :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_wind && has_gas
        Y      = [wind gas]
        labels = ["Wind" "Gas"]
        colors = [:steelblue3 :cyan]

    elseif has_solar && has_gas && has_storage
        Y      = [solar gas discharge]
        labels = ["Solar" "Gas" "Storage (discharge)"]
        colors = [:gold :cyan :mediumaquamarine]
        draw_charge = true

    elseif has_solar && has_gas
        Y      = [solar gas]
        labels = ["Solar" "Gas"]
        colors = [:gold :cyan]
    end

    if has_curt
        Y      = [Y curtailment]
        labels = [labels "Curtailment"]
        colors = [colors :tomato]
    end



    tick_positions = t[1]:Hour(6):t[end]
    tick_labels    = Dates.format.(tick_positions, "d H:MM")

    p = areaplot(
        t, Y;
        xgrid = true, 
        ygrid = true, 
        stack     = :stack,
        fillcolor = colors, 
        label     = labels,
        linecolor = :transparent,
        linewidth = 0,
        legend    = :outerright,
        xlabel    = "Time",
        ylabel    = "MW",
        size      = (1100, 900),
        xticks    = (tick_positions, tick_labels),
    )

    if draw_charge
        areaplot!(p, t, charge_neg;   
            label     = "Storage (charge)",
            color     = :purple,
            alpha     = 0.4,
            linecolor = :transparent,
        )
    end

    plot_demand!(p, result; nofill=true, seriescolor=[:blue], linewidth=3, label="Demand", set_display=false)

    plot!(p;
        title =
            (isempty(sys_file)      ? "" : "Load File: $(sys_file)\n") *
            (isnothing(total_cost)  ? "" : "Optimal Cost: \$" * @sprintf("%.2e", total_cost) * "\n") *
            ("Peak Demand: " * @sprintf("%.2f MW", peak_demand)),
        left_margin = 10mm,
        bottom_margin = 10mm,
    )

    return p
end


function compute_costs_with_fuels_and_energy(uc_results, sys::System)
    exprs = read_realized_expressions(uc_results, list_expression_names(uc_results))
    prod_keys = [k for k in keys(exprs) if startswith(k, "ProductionCostExpression__")]

    # unit costs
    unit_costs = Dict{String,Float64}()
    for k in prod_keys
        df = exprs[k]
        for col in names(df)[2:end]
            unit_costs[string(col)] = get(unit_costs, string(col), 0.0) + sum(df[!, col])
        end
    end

    # dispatched energy 
    energy_mwh = Dict{String,Float64}()
    function accumulate_energy!(df::DataFrame, target::Dict{String,Float64})
        time_col = names(df)[1]
        t = df[!, time_col]
        Δt = (t[2] - t[1]) / Hour(1)
        for col in names(df)[2:end]
            mw = df[!, col]
            target[string(col)] = get(target, string(col), 0.0) + sum(mw) * Δt
        end
    end

    # thermal
    try
        therm_vars = read_realized_variables(uc_results, ["ActivePowerVariable__ThermalStandard"])
        if haskey(therm_vars, "ActivePowerVariable__ThermalStandard")
            accumulate_energy!(therm_vars["ActivePowerVariable__ThermalStandard"], energy_mwh)
        end
    catch e
        @warn "No thermal variables found: $e"
    end

    # renewable
    try
        ren_vars = read_realized_variables(uc_results, ["ActivePowerVariable__RenewableDispatch"])
        if haskey(ren_vars, "ActivePowerVariable__RenewableDispatch")
            accumulate_energy!(ren_vars["ActivePowerVariable__RenewableDispatch"], energy_mwh)
        end
    catch e
        @warn "No renewable variables found: $e"
    end


    fuels = Dict{String,String}()

    # thermal
    for g in get_components(ThermalStandard, sys)
        fuels[string(get_name(g))] = string(get_fuel(g))
    end

    # renewable
    for g in get_components(RenewableDispatch, sys)
        pm = get_prime_mover_type(g)
        fuels[string(get_name(g))] =
            pm == PrimeMovers.PVe ? "PV" :
            pm == PrimeMovers.WT  ? "Wind" : "Renewable"
    end

    # curtailment
    gen = get_generation_data(uc_results)
    cat = make_fuel_dictionary(sys)
    fuel = categorize_data(gen.data, cat; curtailment=true, slacks=false)


    if "Curtailment" in keys(fuel)
        fuel_agg = combine_categories(fuel; names=["Curtailment"])
        if :Curtailment in propertynames(fuel_agg)
            curt = Vector(fuel_agg[!, :Curtailment])
            t = gen.time
            Δt = (t[2] - t[1]) / Hour(1)
            curtailed_mwh = sum(curt) * Δt
            if curtailed_mwh > 1e-6
                energy_mwh["Curtailment"] = curtailed_mwh
                unit_costs["Curtailment"] = 0.0
                fuels["Curtailment"] = "Curtailment"
            end
        end
    else
        @warn "No curtailment data found"
    end


    df_units = DataFrame(Unit=String[], Fuel=String[], Energy_MWh=Float64[], Cost=Float64[])
    for u in union(keys(unit_costs), keys(energy_mwh))
        push!(df_units, (
            u,
            get(fuels, u, "Unknown"),
            get(energy_mwh, u, 0.0),
            get(unit_costs, u, 0.0),
        ))
    end
    sort!(df_units, :Cost, rev=true)

    df_fuel = combine(groupby(df_units, :Fuel),
                      :Energy_MWh => sum => :Energy_MWh,
                      :Cost => sum => :TotalCost)
    sort!(df_fuel, :TotalCost, rev=true)

    total_cost = sum(df_units.Cost)
    return total_cost, df_units, df_fuel
end
